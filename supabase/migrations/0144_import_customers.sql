-- =============================================================================
-- 0144_import_customers.sql — customers in an import (AceStock, Phase 6E)
--
-- A shop's customer list comes over with the same staged import as its
-- catalog (0142–0143), as rows of kind 'customer':
--   data: first_name, last_name, phone, email, tax_exempt_id, player_notes,
--         store_credit, gift_card_code, gift_card_balance,
--         racquet_brand, racquet_model, racquet_grip, racquet_barcode.
-- A row matches a customer already here by email, then by phone (the last 10
-- digits). Then:
--   - new: the customer is added (opted in to nothing: consent isn't
--     imported), with their opening store credit and gift card balance, each
--     recorded as "Import IMP-1001", and their racquet;
--   - already here: only blanks are filled in (phone, email, tax exempt ID,
--     notes), never overwritten; a racquet or gift card not yet on file is
--     added; store credit is not added again (posting the same file twice
--     would double it), so the preview says so.
-- preview_import and post_import are restated from 0142/0143 with a branch
-- for customer rows; the product path is unchanged. Admins only. Re-runnable.
-- =============================================================================

alter table import_rows drop constraint if exists import_rows_kind_check;
alter table import_rows add constraint import_rows_kind_check check (kind in ('product', 'customer'));

-- The last 10 digits of a phone number, for matching; null when too short.
create or replace function import_phone_key(p_phone text)
returns text
language sql
immutable
set search_path = public, pg_temp
as $$
  select case when char_length(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g')) >= 7
              then right(regexp_replace(p_phone, '\D', '', 'g'), 10) end;
$$;

-- The customer already here a row is: same email, else same phone.
create or replace function import_customer_match(p_email text, p_phone text)
returns uuid
language sql
stable
set search_path = public, pg_temp
as $$
  select coalesce(
    (select c.id from customers c
      where p_email is not null and lower(btrim(c.email)) = lower(p_email)
      order by c.is_active desc, c.created_at limit 1),
    (select c.id from customers c
      where import_phone_key(p_phone) is not null and import_phone_key(c.phone_number) = import_phone_key(p_phone)
      order by c.is_active desc, c.created_at limit 1));
$$;

-- What posting one customer row would do, and why (like import_check_product).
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
  if v_card_bal > 0 and v_card is null then
    action := 'error'; message := 'A gift card balance needs the card''s code'; return;
  end if;
  if (v_r_barcode is not null or v_r_grip is not null) and v_r_model is null then
    action := 'error'; message := 'A racquet needs its model'; return;
  end if;

  target_id := import_customer_match(v_email, v_phone);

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
      case when v_r_model is not null then format('racquet %s', trim(coalesce(v_r_brand || ' ', '') || v_r_model)) end);
    return;
  end if;

  select * into v_customer from customers where id = target_id;
  if v_phone is not null and v_customer.phone_number is null then v_changes := v_changes || 'phone'::text; end if;
  if v_email is not null and v_customer.email is null then v_changes := v_changes || 'email'::text; end if;
  if v_exempt_id is not null and not v_customer.tax_exempt then v_changes := v_changes || 'tax exempt'::text; end if;
  if v_notes is not null and v_customer.player_notes is null then v_changes := v_changes || 'notes'::text; end if;
  if v_card is not null and v_card_id is null then v_changes := v_changes || format('gift card %s', v_card); end if;
  if v_r_model is not null and not v_has_racquet then
    v_changes := v_changes || format('racquet %s', trim(coalesce(v_r_brand || ' ', '') || v_r_model));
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
           tax_exempt    = tax_exempt or v_exempt_id is not null,
           tax_exempt_id = coalesce(tax_exempt_id, v_exempt_id),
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

-- The same customer twice in one file: email, else phone, else name.
create or replace function import_customer_key(p_data jsonb)
returns text
language sql
immutable
set search_path = public, pg_temp
as $$
  select coalesce(
    'email:' || lower(import_text(p_data -> 'email')),
    'phone:' || import_phone_key(import_text(p_data -> 'phone')),
    'name:' || lower(coalesce(import_text(p_data -> 'first_name'), '')) || '|'
            || lower(coalesce(import_text(p_data -> 'last_name'), '')));
$$;

-- One row checked, whatever its kind. Internal.
create or replace function import_check_row(p_batch import_batches, p_kind text, p_data jsonb,
                                            out action text, out message text, out target_id uuid)
language plpgsql
stable
set search_path = public, pg_temp
as $$
begin
  if p_kind = 'customer' then
    select c.action, c.message, c.target_id into action, message, target_id from import_check_customer(p_data) c;
  else
    select c.action, c.message, c.target_id into action, message, target_id from import_check_product(p_batch, p_data) c;
  end if;
end;
$$;

-- 0142's preview, with customer rows (only the check and the duplicate key
-- now depend on the row's kind).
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
    select * into v_check from import_check_row(v_batch, v_row.kind, v_row.data);
    v_key := case when v_row.kind = 'customer' then import_customer_key(v_row.data)
                  else import_product_key(v_row.data) end;
    if v_check.action <> 'error' and v_seen ? v_key then
      if v_row.kind = 'product' and import_text(v_row.data -> 'frame_barcode') is not null then
        v_check.message := format('Another frame of row %s''s product', v_seen ->> v_key);
        v_check.action := case when v_check.action = 'new' then 'update' else v_check.action end;
      else
        v_check.action := 'error';
        v_check.message := format('Same %s as row %s', v_row.kind, v_seen ->> v_key);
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
  'Works out what each row of a staged import would do (new / update / skip / error) and returns the totals. Admins only (0142, customers 0144).';

-- 0143's post, with customer rows.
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
    select * into v_check from import_check_row(v_batch, v_row.kind, v_row.data);
    if v_check.action = 'error' then
      raise exception 'Row %: %', v_row.row_no, v_check.message;
    end if;
    update import_rows
       set action = v_check.action,
           message = v_check.message,
           target_id = case when v_row.kind = 'customer'
                            then import_post_customer(v_batch, v_row.data, v_check.action, v_check.target_id)
                            else import_post_product(v_batch, v_row.data, v_check.action, v_check.target_id) end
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
  'Brings a staged import into the shop in one go: new categories and fields, products with their stock and frames, and customers with their opening balances and racquets. Admins only (0143, customers 0144).';

revoke all on function import_phone_key(text), import_customer_match(text, text), import_check_customer(jsonb),
  import_post_customer(import_batches, jsonb, text, uuid), import_customer_key(jsonb),
  import_check_row(import_batches, text, jsonb)
  from public, anon, authenticated;
revoke all on function preview_import(uuid), post_import(uuid, boolean) from public, anon;
grant execute on function preview_import(uuid), post_import(uuid, boolean) to authenticated;
