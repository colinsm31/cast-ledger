-- =============================================================================
-- 0142_import_batches.sql — staged imports and their preview (AceStock, 6E)
--
-- A shop moving from another POS brings its catalog in from that system's CSV
-- exports. The web app reads the file and applies the admin's column choices
-- (which column is the price, which becomes a product field such as Grip
-- size, which is left out); the database checks every row before anything
-- changes. Adds:
--   1. import_batches — one file being brought in, numbered IMP-1001…: where
--      it came from, its status (staged → posted, or cancelled), the
--      categories and fields the admin chose to add with it, and who did what
--      when.
--   2. import_rows — the file's rows after the column choices, each with what
--      posting it would do: new, update, skip (already the same) or error,
--      and why.
--   3. import_mappings — the column choices saved per source and file layout,
--      so the next file in the same layout opens with them set.
--   4. preview_import(batch) — works out each row's action and message and
--      returns the totals. Product rows match an existing product by UPC,
--      then SKU, then category + brand + name + fields. Nothing is created
--      here; 0143 posts.
--   5. cancel_import(batch) — drops a staged batch (kept for the record).
--
-- Admins only, throughout. A row's values arrive as the file had them (text);
-- they're checked here, never trusted. Re-runnable.
-- =============================================================================

create sequence if not exists import_batch_number_seq start with 1001;

create table if not exists import_batches (
  id              uuid primary key default gen_random_uuid(),
  number          integer not null unique default nextval('import_batch_number_seq'),
  source          text not null,
  file_name       text,
  status          text not null default 'staged' check (status in ('staged', 'posted', 'cancelled')),
  -- [{"name": "Clothing", "serialized": false}, …]: categories posting adds.
  new_categories  jsonb not null default '[]',
  -- [{"category": "Racquets", "name": "head_size", "value_type": "number", "unit": "in²"}, …]
  new_attributes  jsonb not null default '[]',
  -- Totals by action once checked or posted: {"new": 3, "update": 1, "skip": 0, "error": 0}.
  summary         jsonb,
  created_by      uuid references profiles (id) default auth.uid(),
  created_at      timestamptz not null default now(),
  posted_by       uuid references profiles (id),
  posted_at       timestamptz,
  cancelled_by    uuid references profiles (id),
  cancelled_at    timestamptz,
  constraint ck_import_batches_source check (char_length(btrim(source)) between 1 and 60),
  constraint ck_import_batches_file_name check (file_name is null or char_length(file_name) <= 200),
  constraint ck_import_batches_new_categories check (jsonb_typeof(new_categories) = 'array'),
  constraint ck_import_batches_new_attributes check (jsonb_typeof(new_attributes) = 'array')
);
alter sequence import_batch_number_seq owned by import_batches.number;
comment on table import_batches is 'A file brought in from another system, numbered IMP-<number> (0142)';

create table if not exists import_rows (
  batch_id   uuid not null references import_batches (id) on delete cascade,
  row_no     integer not null check (row_no >= 1),
  kind       text not null check (kind in ('product')),
  data       jsonb not null check (jsonb_typeof(data) = 'object'),
  action     text check (action in ('new', 'update', 'skip', 'error')),
  message    text,
  target_id  uuid,
  primary key (batch_id, row_no)
);
comment on table import_rows is 'An imported file''s rows after the column choices, with what posting each does (0142)';
comment on column import_rows.target_id is 'The product (or customer) the row matched or created';

create table if not exists import_mappings (
  id           uuid primary key default gen_random_uuid(),
  source       text not null,
  headers_key  text not null,
  mapping      jsonb not null check (jsonb_typeof(mapping) = 'object'),
  updated_by   uuid references profiles (id) default auth.uid(),
  updated_at   timestamptz not null default now(),
  constraint ck_import_mappings_source check (char_length(btrim(source)) between 1 and 60),
  constraint ck_import_mappings_headers_key check (char_length(headers_key) between 1 and 4000),
  unique (source, headers_key)
);
comment on table import_mappings is 'Saved import column choices per source and file layout (0142)';

drop trigger if exists trg_import_mappings_updated_at on import_mappings;
create trigger trg_import_mappings_updated_at before update on import_mappings
  for each row execute function set_updated_at();

-- Access: admins only. Batches and rows are added directly (rows only while
-- their batch is staged); their status and actions change only through the
-- functions below.
alter table import_batches  enable row level security;
alter table import_rows     enable row level security;
alter table import_mappings enable row level security;

drop policy if exists import_batches_admin_read on import_batches;
create policy import_batches_admin_read on import_batches for select to authenticated using (is_admin());
drop policy if exists import_batches_admin_insert on import_batches;
create policy import_batches_admin_insert on import_batches for insert to authenticated
  with check (is_admin() and status = 'staged');

drop policy if exists import_rows_admin_read on import_rows;
create policy import_rows_admin_read on import_rows for select to authenticated using (is_admin());
drop policy if exists import_rows_admin_insert on import_rows;
create policy import_rows_admin_insert on import_rows for insert to authenticated
  with check (is_admin() and exists (select 1 from import_batches b where b.id = batch_id and b.status = 'staged'));

drop policy if exists import_mappings_admin_read on import_mappings;
create policy import_mappings_admin_read on import_mappings for select to authenticated using (is_admin());
drop policy if exists import_mappings_admin_insert on import_mappings;
create policy import_mappings_admin_insert on import_mappings for insert to authenticated with check (is_admin());
drop policy if exists import_mappings_admin_update on import_mappings;
create policy import_mappings_admin_update on import_mappings for update to authenticated
  using (is_admin()) with check (is_admin());
drop policy if exists import_mappings_admin_delete on import_mappings;
create policy import_mappings_admin_delete on import_mappings for delete to authenticated using (is_admin());

revoke all on import_batches, import_rows, import_mappings from anon, authenticated;
revoke all on sequence import_batch_number_seq from anon, authenticated;
grant usage on sequence import_batch_number_seq to authenticated;
grant select on import_batches, import_rows to authenticated;
grant insert (id, source, file_name, new_categories, new_attributes) on import_batches to authenticated;
grant insert (batch_id, row_no, kind, data) on import_rows to authenticated;
grant select, delete on import_mappings to authenticated;
grant insert (id, source, headers_key, mapping) on import_mappings to authenticated;
grant update (mapping) on import_mappings to authenticated;

drop trigger if exists trg_enforce_staff_writer on import_batches;
create trigger trg_enforce_staff_writer before insert or update or delete on import_batches
  for each statement execute function enforce_staff_writer();
drop trigger if exists trg_enforce_staff_writer on import_rows;
create trigger trg_enforce_staff_writer before insert or update or delete on import_rows
  for each statement execute function enforce_staff_writer();
drop trigger if exists trg_enforce_staff_writer on import_mappings;
create trigger trg_enforce_staff_writer before insert or update or delete on import_mappings
  for each statement execute function enforce_staff_writer();

-- ---------------------------------------------------------------------------
-- Reading a row's values. Internal helpers: not callable by signed-in users.
-- ---------------------------------------------------------------------------

-- A row's text value, trimmed; null when missing or blank.
create or replace function import_text(p_value jsonb)
returns text
language sql
immutable
set search_path = public, pg_temp
as $$
  select nullif(btrim(p_value #>> '{}'), '');
$$;

-- A row's number: null when blank, NaN when it isn't a number. "$1,299.00"
-- and "12.5" read as numbers; "about 3" doesn't.
create or replace function import_number(p_value jsonb)
returns numeric
language sql
immutable
set search_path = public, pg_temp
as $$
  select case
           when import_text(p_value) is null then null
           when replace(replace(import_text(p_value), '$', ''), ',', '') ~ '^-?[0-9]+(\.[0-9]+)?$'
             then replace(replace(import_text(p_value), '$', ''), ',', '')::numeric
           else 'NaN'::numeric
         end;
$$;

-- The batch's category by name: an existing one, or one the batch adds.
-- Returns its id (null if it's being added) and whether frames are tracked one by one.
create or replace function import_category(p_batch import_batches, p_name text,
                                           out category_id uuid, out serialized boolean, out is_known boolean)
language plpgsql
stable
set search_path = public, pg_temp
as $$
begin
  is_known := false;
  select c.id, c.serialized_default into category_id, serialized
    from categories c where lower(c.name) = lower(p_name);
  if category_id is not null then
    is_known := true;
    return;
  end if;
  select coalesce((n ->> 'serialized')::boolean, false) into serialized
    from jsonb_array_elements(p_batch.new_categories) n
   where lower(btrim(n ->> 'name')) = lower(p_name)
   limit 1;
  is_known := serialized is not null;
end;
$$;

-- The field definitions a row may use in a category: the category's own and
-- those the batch adds to it. {"grip_size": {"value_type": "enum", "required": true, "enum_values": [...]}, …}
create or replace function import_category_fields(p_batch import_batches, p_category_id uuid, p_category_name text)
returns jsonb
language sql
stable
set search_path = public, pg_temp
as $$
  select coalesce(jsonb_object_agg(name, def), '{}')
    from (
      select a.name, jsonb_build_object('value_type', a.value_type, 'required', a.required,
                                        'enum_values', coalesce(a.enum_values, '[]')) as def
        from attribute_defs a
       where a.category_id = p_category_id
      union all
      select n ->> 'name', jsonb_build_object('value_type', n ->> 'value_type', 'required', false,
                                              'enum_values', '[]'::jsonb)
        from jsonb_array_elements(p_batch.new_attributes) n
       where lower(btrim(n ->> 'category')) = lower(p_category_name)
         and not exists (select 1 from attribute_defs a
                          where a.category_id = p_category_id and a.name = n ->> 'name')
    ) d;
$$;

-- The existing product a row is: same UPC, else same SKU, else the same
-- category, brand, name and fields.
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
    (select p.id from products p
      where p.category_id = p_category_id
        and lower(coalesce(p.brand, '')) = lower(coalesce(p_brand, ''))
        and lower(p.name) = lower(p_name)
        and p.attributes = p_attributes
      order by p.created_at
      limit 1));
$$;

-- What posting one product row would do, and why. Used by the preview and
-- again, row by row, when posting (0143), so both always agree.
--   data: category, brand, name, description, sku, barcode, price, cost, qty,
--         reorder_point, vendor, vendor_sku, attributes {field: value},
--         frame_barcode, frame_status ('in_stock' or 'demo').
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
  if v_reorder <> trunc(v_reorder) then
    action := 'error'; message := 'The reorder point must be a whole number'; return;
  end if;
  if v_cat.serialized and v_qty <> trunc(v_qty) then
    action := 'error'; message := format('%s are counted one by one: the quantity must be a whole number', v_cat_name); return;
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
    if v_def ->> 'value_type' = 'enum' and not (v_def -> 'enum_values') ? (v_value #>> '{}') then
      v_notes := v_notes || format('adds "%s" to %s', v_value #>> '{}', v_key);
    end if;
  end loop;

  target_id := import_product_match(v_cat.category_id, v_brand, v_name, v_attrs, v_sku, v_barcode);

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
    if v_cat.category_id is null then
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
  if v_barcode is not null and (v_product.barcode is null or barcode_canonical(v_barcode) <> barcode_canonical(v_product.barcode)) then
    v_changes := v_changes || format('UPC %s', v_barcode);
  end if;
  if v_vendor is not null and v_product.vendor_id is distinct from
       (select id from vendors where lower(btrim(name)) = lower(v_vendor)) then
    v_changes := v_changes || format('vendor %s', v_vendor);
  end if;
  if v_vendor_sku is not null and v_vendor_sku is distinct from v_product.vendor_sku then
    v_changes := v_changes || format('vendor SKU %s', v_vendor_sku);
  end if;
  if v_frame is not null and v_unit is null then
    v_changes := v_changes || format('adds frame %s%s', v_frame, case when v_frame_status = 'demo' then ' (demo)' else '' end);
  end if;

  -- Stock already here is never added to again: a second file (or the same
  -- one twice) would count it twice. Counts are corrected with a stock count.
  if v_qty is not null and v_frame is null then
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

-- The same product twice in one file: its key (UPC, else SKU, else category +
-- brand + name + fields), so the preview can say which row came first.
create or replace function import_product_key(p_data jsonb)
returns text
language sql
immutable
set search_path = public, pg_temp
as $$
  select coalesce(
    'upc:' || barcode_canonical(import_text(p_data -> 'barcode')),
    'sku:' || import_text(p_data -> 'sku'),
    'key:' || lower(coalesce(import_text(p_data -> 'category'), '')) || '|'
           || lower(coalesce(import_text(p_data -> 'brand'), '')) || '|'
           || lower(coalesce(import_text(p_data -> 'name'), '')) || '|'
           || coalesce(p_data -> 'attributes', '{}')::text);
$$;

-- The batch's own additions must be well formed before any row is checked.
create or replace function import_check_batch(p_batch import_batches)
returns void
language plpgsql
stable
set search_path = public, pg_temp
as $$
declare
  v_el jsonb;
begin
  for v_el in select * from jsonb_array_elements(p_batch.new_categories) loop
    if jsonb_typeof(v_el) <> 'object' or char_length(coalesce(btrim(v_el ->> 'name'), '')) not between 1 and 60 then
      raise exception 'A new category needs a name of 1 to 60 characters';
    end if;
  end loop;
  for v_el in select * from jsonb_array_elements(p_batch.new_attributes) loop
    if jsonb_typeof(v_el) <> 'object'
       or coalesce(v_el ->> 'name', '') !~ '^[a-z][a-z0-9_]{0,39}$'
       or coalesce(v_el ->> 'value_type', '') not in ('number', 'text', 'enum', 'bool')
       or char_length(coalesce(btrim(v_el ->> 'category'), '')) = 0
       or char_length(coalesce(v_el ->> 'unit', '')) > 20 then
      raise exception 'A new field needs a category, a name like head_size and a type (number, text, enum or bool)';
    end if;
  end loop;
end;
$$;

-- The admin who may run an import, and the batch, locked; staged only.
create or replace function import_lock_batch(p_batch_id uuid)
returns import_batches
language plpgsql
set search_path = public, pg_temp
as $$
declare
  v_batch import_batches%rowtype;
begin
  perform require_staff();
  if not is_admin() then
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

-- What each row of a staged batch would do; returns the totals.
create or replace function preview_import(p_batch_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_batch   import_batches%rowtype := import_lock_batch(p_batch_id);
  v_row     import_rows%rowtype;
  v_check   record;
  v_seen    jsonb := '{}';
  v_key     text;
  v_summary jsonb;
begin
  perform import_check_batch(v_batch);

  for v_row in select * from import_rows where batch_id = p_batch_id order by row_no loop
    select * into v_check from import_check_product(v_batch, v_row.data);
    v_key := import_product_key(v_row.data);
    if v_check.action <> 'error' and v_seen ? v_key then
      if import_text(v_row.data -> 'frame_barcode') is not null then
        v_check.message := format('Another frame of row %s''s product', v_seen ->> v_key);
        v_check.action := case when v_check.action = 'new' then 'update' else v_check.action end;
      else
        v_check.action := 'error';
        v_check.message := format('Same product as row %s', v_seen ->> v_key);
      end if;
    end if;
    if not v_seen ? v_key then
      v_seen := v_seen || jsonb_build_object(v_key, v_row.row_no);
    end if;
    update import_rows
       set action = v_check.action, message = v_check.message, target_id = v_check.target_id
     where batch_id = p_batch_id and row_no = v_row.row_no;
  end loop;

  select jsonb_build_object(
           'new',    count(*) filter (where action = 'new'),
           'update', count(*) filter (where action = 'update'),
           'skip',   count(*) filter (where action = 'skip'),
           'error',  count(*) filter (where action = 'error'))
    into v_summary
    from import_rows where batch_id = p_batch_id;
  update import_batches set summary = v_summary where id = p_batch_id;
  return v_summary;
end;
$$;

comment on function preview_import(uuid) is
  'Works out what each row of a staged import would do (new / update / skip / error) and returns the totals. Admins only (0142).';

create or replace function cancel_import(p_batch_id uuid)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  perform import_lock_batch(p_batch_id);
  update import_batches
     set status = 'cancelled', cancelled_by = auth.uid(), cancelled_at = now()
   where id = p_batch_id;
end;
$$;

comment on function cancel_import(uuid) is 'Drops a staged import without posting it (kept for the record). Admins only (0142).';

revoke all on function import_text(jsonb), import_number(jsonb),
  import_category(import_batches, text), import_category_fields(import_batches, uuid, text),
  import_product_match(uuid, text, text, jsonb, text, text),
  import_check_product(import_batches, jsonb), import_product_key(jsonb),
  import_check_batch(import_batches), import_lock_batch(uuid)
  from public, anon, authenticated;
revoke all on function preview_import(uuid), cancel_import(uuid) from public, anon;
grant execute on function preview_import(uuid), cancel_import(uuid) to authenticated;
