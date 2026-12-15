-- =============================================================================
-- 0149_import_review_small_fixes.sql — smaller import fixes (AceStock, 6E code
-- review: finding 14)
--
--   1. One category lookup for the whole import, import_category_id(): spaces
--      around the name don't matter, and when two categories differ only in
--      case ("Bags" and "bags") the one written exactly as in the file wins
--      (before, such a pair broke the import or one was picked at random).
--   2. A new category's "track each item" must be true or false.
--   3. Posting locks the products and customers it changes up front, in the
--      order a sale locks them, so the two can't deadlock.
--   4. Price history names the import: source 'import', not 'edit'.
--   5. A new gift card's code must be 4 to 60 characters.
--   6. Saved column choices keep who changed them last (updated_by was only
--      ever the person who first saved them).
--
-- Functions are restated from 0134, 0142, 0143, 0146 and 0147 with only those
-- changes. Re-runnable.
-- =============================================================================

-- 1. The category a name in the file means ------------------------------------------------
create or replace function import_category_id(p_name text)
returns uuid
language sql
stable
set search_path = public, pg_temp
as $$
  select c.id from categories c
   where lower(btrim(c.name)) = lower(btrim(p_name))
   order by c.name = btrim(p_name) desc, c.sort_order, c.id
   limit 1;
$$;
revoke all on function import_category_id(text) from public, anon, authenticated;

create or replace function import_category(p_batch import_batches, p_name text, OUT category_id uuid, OUT serialized boolean, OUT is_known boolean)
 RETURNS record
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  is_known := false;
  category_id := import_category_id(p_name);
  if category_id is not null then
    is_known := true;
    select c.serialized_default into serialized from categories c where c.id = category_id;
    return;
  end if;
  select coalesce((n ->> 'serialized')::boolean, false) into serialized
    from jsonb_array_elements(p_batch.new_categories) n
   where lower(btrim(n ->> 'name')) = lower(p_name)
   limit 1;
  is_known := serialized is not null;
end;
$function$;

-- The batch's own new fields are added to their categories before any row is
-- checked (0147), so the category's fields are all there is: reading the batch
-- as well gave them to a category whose name differs only in case.
create or replace function import_category_fields(p_batch import_batches, p_category_id uuid, p_category_name text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select coalesce(jsonb_object_agg(a.name, jsonb_build_object('value_type', a.value_type, 'required', a.required,
                                                              'enum_values', coalesce(a.enum_values, '[]'))), '{}')
    from attribute_defs a
   where a.category_id = p_category_id;
$function$;

create or replace function import_add_categories_and_fields(p_batch import_batches)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_el  jsonb;
  v_cat uuid;
begin
  for v_el in select * from jsonb_array_elements(p_batch.new_categories) loop
    if import_category_id(v_el ->> 'name') is null then
      insert into categories (name, sort_order, serialized_default)
      values (btrim(v_el ->> 'name'),
              coalesce((select max(sort_order) + 1 from categories), 0),
              coalesce((v_el ->> 'serialized')::boolean, false));
    end if;
  end loop;

  for v_el in select * from jsonb_array_elements(p_batch.new_attributes) loop
    v_cat := import_category_id(v_el ->> 'category');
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
$function$;

create or replace function import_post_product(p_batch import_batches, p_data jsonb, p_action text, p_target uuid)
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
$function$;

create or replace function import_run_rows(p_batch import_batches, p_trial boolean, OUT row_nos integer[], OUT actions text[], OUT messages text[], OUT targets uuid[])
 RETURNS record
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
 SET enable_seqscan TO 'off'
AS $function$
declare
  c_undo     constant text := 'IMPUN';  -- our own code for undoing a trial
  v_batch    import_batches%rowtype := p_batch;
  v_row      import_rows%rowtype;
  v_check    record;
  v_code     record;
  v_action   text;
  v_message  text;
  v_target   uuid;
  v_pos      integer;
  v_made     boolean;
  -- Products and customers earlier rows were for, and whether the file made them.
  v_seen     uuid[] := '{}';
  v_seen_row integer[] := '{}';
  v_seen_new boolean[] := '{}';
  -- Codes earlier rows used, with the row and what it was for.
  v_codes    text[] := '{}';
  v_code_row integer[] := '{}';
  v_code_of  uuid[] := '{}';
begin
  row_nos := '{}'; actions := '{}'; messages := '{}'; targets := '{}';

  begin
    -- Only categories the shop doesn't have yet are new (and said to be).
    select coalesce(jsonb_agg(n), '[]') into v_batch.new_categories
      from jsonb_array_elements(p_batch.new_categories) n
     where import_category_id(n ->> 'name') is null;
    perform import_add_categories_and_fields(v_batch);

    for v_row in select * from import_rows where batch_id = p_batch.id order by row_no loop
      v_action := null; v_message := null; v_target := null; v_made := false;
      begin
        if v_row.kind = 'customer' then
          select * into v_check from import_check_customer(v_row.data);
        else
          select * into v_check from import_check_product(v_batch, v_row.data);
        end if;
        v_action := v_check.action; v_message := v_check.message; v_target := v_check.target_id;

        -- Already on an earlier row? Only another barcoded frame of the same
        -- racquet may be.
        v_pos := array_position(v_seen, v_target);
        if v_action <> 'error' and v_target is not null and v_pos is not null then
          if v_row.kind = 'product' and import_text(v_row.data -> 'frame_barcode') is not null then
            v_message := format('Another frame of row %s''s product', v_seen_row[v_pos]);
            v_made := v_seen_new[v_pos];
          else
            v_action := 'error';
            v_message := format('Same %s as row %s', v_row.kind, v_seen_row[v_pos]);
          end if;
        end if;
        if v_action <> 'error' then
          for v_code in select * from import_row_codes(v_row.kind, v_row.data) loop
            v_pos := array_position(v_codes, v_code.code);
            if v_pos is not null and not (v_code.is_product_code and v_code_of[v_pos] is not distinct from v_target) then
              v_action := 'error';
              v_message := format('%s is also on row %s', v_code.label, v_code_row[v_pos]);
              exit;
            end if;
          end loop;
        end if;

        if v_action in ('new', 'update') then
          v_made := v_made or v_action = 'new';
          if v_row.kind = 'customer' then
            v_target := import_post_customer(v_batch, v_row.data, v_action, v_target);
          else
            v_target := import_post_product(v_batch, v_row.data, v_action, v_target);
          end if;
          if p_trial and not v_made then
            raise exception using errcode = c_undo, message = 'undo';
          end if;
        end if;
      exception
        when others then
          if sqlstate = c_undo then
            null;  -- the trial of one row is undone; what it would do stands
          elsif left(sqlstate, 2) in ('40', '53', '55', '57') then
            raise;  -- the database is busy or stopping: not the row's fault
          else
            v_action := 'error'; v_message := sqlerrm;
          end if;
      end;

      if v_action = 'error' then
        v_target := null;
      else
        if array_position(v_seen, v_target) is null then
          v_seen := array_append(v_seen, v_target);
          v_seen_row := array_append(v_seen_row, v_row.row_no);
          v_seen_new := array_append(v_seen_new, v_made);
        end if;
        for v_code in select * from import_row_codes(v_row.kind, v_row.data) loop
          v_codes := array_append(v_codes, v_code.code);
          v_code_row := array_append(v_code_row, v_row.row_no);
          v_code_of := array_append(v_code_of, v_target);
        end loop;
      end if;
      row_nos := array_append(row_nos, v_row.row_no);
      actions := array_append(actions, v_action);
      messages := array_append(messages, v_message);
      -- What a trial makes is gone afterwards, so it's never named.
      targets := array_append(targets, case when p_trial and v_made then null else v_target end);
    end loop;

    if p_trial then
      raise exception using errcode = c_undo, message = 'undo';
    end if;
  exception
    when sqlstate 'IMPUN' then null;
  end;
end;
$function$;

-- 2. The batch's own additions --------------------------------------------------------------
create or replace function import_check_batch(p_batch import_batches)
 RETURNS void
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_el jsonb;
begin
  for v_el in select * from jsonb_array_elements(p_batch.new_categories) loop
    if jsonb_typeof(v_el) <> 'object' or char_length(coalesce(btrim(v_el ->> 'name'), '')) not between 1 and 60 then
      raise exception 'A new category needs a name of 1 to 60 characters';
    end if;
    if v_el ? 'serialized' and jsonb_typeof(v_el -> 'serialized') <> 'boolean' then
      raise exception 'The new category % must say true or false for tracking each item on its own', btrim(v_el ->> 'name');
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
$function$;

-- 3. Posting ------------------------------------------------------------------------------------
create or replace function post_import(p_batch_id uuid, p_skip_errors boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_batch   import_batches%rowtype := import_lock_batch(p_batch_id);
  v_run     record;
  v_errors  integer;
  v_summary jsonb;
begin
  perform import_check_complete(v_batch);
  perform import_check_batch(v_batch);
  -- Everything the preview says this import changes, locked before any row is
  -- posted, in the order a sale locks (products, then customers, each by id),
  -- so an import and a sale never wait on each other (0149).
  perform 1 from products
   where id in (select target_id from import_rows where batch_id = p_batch_id and kind = 'product' and action = 'update')
   order by id for no key update;
  perform 1 from customers
   where id in (select target_id from import_rows where batch_id = p_batch_id and kind = 'customer' and action = 'update')
   order by id for no key update;
  -- Price history says the change came from an import.
  perform set_config('acestock.cost_source', 'import', true);
  select * into v_run from import_run_rows(v_batch, false);
  perform set_config('acestock.cost_source', '', true);
  v_summary := import_save_results(p_batch_id, v_run.row_nos, v_run.actions, v_run.messages, v_run.targets);
  -- Rows with errors stop everything unless they're to be left out.
  v_errors := (v_summary ->> 'error')::integer;
  if v_errors > 0 and not coalesce(p_skip_errors, false) then
    raise exception '% row% of this import can''t be brought in; fix them or leave them out',
      v_errors, case when v_errors = 1 then '' else 's' end;
  end if;
  update import_batches
     set status = 'posted', posted_by = auth.uid(), posted_at = now()
   where id = p_batch_id;
  perform import_clear_customer_rows(p_batch_id);
  return v_summary;
end;
$function$;

-- 4. Price history --------------------------------------------------------------------------------
alter table product_price_changes drop constraint if exists product_price_changes_source_check;
alter table product_price_changes add constraint product_price_changes_source_check
  check (source in ('created', 'edit', 'receiving', 'import'));

create or replace function log_product_price_change()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_source text := case when current_setting('acestock.cost_source', true) in ('receiving', 'import')
                        then current_setting('acestock.cost_source', true) else 'edit' end;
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
$function$;

-- 5. Customers -------------------------------------------------------------------------------------
create or replace function import_post_customer(p_batch import_batches, p_data jsonb, p_action text, p_target uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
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
    if char_length(v_card) not between 4 and 60 then
      raise exception 'Gift card code % must be 4 to 60 characters: a short code is easy to guess', v_card;
    end if;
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
$function$;

-- 6. Saved column choices ----------------------------------------------------------------------------
create or replace function set_import_mapping_updated_by()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
begin
  new.updated_by := auth.uid();
  return new;
end;
$$;
revoke all on function set_import_mapping_updated_by() from public, anon, authenticated;

drop trigger if exists trg_import_mappings_updated_by on import_mappings;
create trigger trg_import_mappings_updated_by before update on import_mappings
  for each row execute function set_import_mapping_updated_by();
