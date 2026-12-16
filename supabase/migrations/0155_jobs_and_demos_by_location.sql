-- =============================================================================
-- 0155_jobs_and_demos_by_location.sql — string jobs and demos at their store
-- (AceStock, Phase 6D)
--
-- Adds move_string_job: a job that hasn't been strung can be moved to another
-- store, which checks that store has the strings.
--
-- Restates, changing only what's named:
--   string_job_side — availability is the job's store's. It takes the store;
--     left out, it's the register's.
--   guard_string_job_strings (and its trigger) — passes the job's store, and
--     checks both strings again when the store changes.
--   advance_string_job — the strings used come out of the job's store, at
--     whichever register it's completed. Pickup and payment work anywhere.
--   check_out_demo — a frame recorded at another store can't be lent here.
--   check_in_demo — a returned frame is now in the store that took it back.
--   receipt_email_content, job_status_for_link — the store's address, if it
--     has its own; the status page also uses the store's tax rate, and names
--     the store once the shop has more than one.
--   job_ready_values — {store}, the job's store, for ready messages.
--
-- Re-runnable.
-- =============================================================================

-- 1. Strings are reserved and used at the job's store ---------------------------------
drop function if exists string_job_side(uuid, uuid, boolean, text);
CREATE OR REPLACE FUNCTION public.string_job_side(p_product_id uuid, p_job_id uuid, p_check_available boolean, p_side text, p_location_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(brand text, name text, specs jsonb)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_product   products%rowtype;
  v_category  text;
  v_label     text;
  v_missing   text;
  v_on_hand   numeric;
  v_committed integer;
  v_location  uuid;
begin
  perform require_staff();

  select p.* into v_product from products p where p.id = p_product_id for no key update;
  if not found then
    raise exception 'Unknown string %', p_product_id;
  end if;
  select c.name into v_category from categories c where c.id = v_product.category_id;
  v_label := trim(coalesce(v_product.brand || ' ', '') || v_product.name);

  if v_category is distinct from 'Strings' then
    raise exception 'The % (%) isn''t a string', p_side, v_label;
  end if;
  if not v_product.is_active then
    raise exception '% is no longer active, so it can''t be used for a string job', v_label;
  end if;

  -- Every string attribute (color, gauge, …) must be set on the catalog string.
  select string_agg(a.name, ', ' order by a.sort_order) into v_missing
    from attribute_defs a
    join categories c on c.id = a.category_id and c.name = 'Strings'
   where coalesce(v_product.attributes->>a.name, '') = '';
  if v_missing is not null then
    raise exception '% has no % set in the catalog', v_label, v_missing;
  end if;

  select coalesce(jsonb_object_agg(a.name, v_product.attributes->a.name), '{}'::jsonb) into specs
    from attribute_defs a
    join categories c on c.id = a.category_id and c.name = 'Strings';

  if p_check_available and coalesce((select block_oversell from settings where id), false) then
    v_location := coalesce(p_location_id, current_location_id());
    select coalesce(sum(t.qty), 0) into v_on_hand from inventory_txns t
     where t.product_id = p_product_id and t.location_id = v_location;
    select count(*) into v_committed
      from string_jobs j
     where j.status = 'entered'
       and j.location_id = v_location
       and j.id is distinct from p_job_id
       and (j.main_product_id = p_product_id or j.cross_product_id = p_product_id);
    if v_on_hand - v_committed < 1 then
      raise exception '% (%) has none available%', v_label,
        (select string_agg(value, ' ' order by key) from jsonb_each_text(specs)),
        -- Which store only matters once there's more than one.
        case when (select count(*) from locations) > 1
             then ' at ' || (select l.name from locations l where l.id = v_location) else '' end;
    end if;
  end if;

  brand := v_product.brand;
  name  := v_product.name;
  return next;
end;
$function$;
revoke all on function string_job_side(uuid, uuid, boolean, text, uuid) from public, anon;
grant execute on function string_job_side(uuid, uuid, boolean, text, uuid) to authenticated;

CREATE OR REPLACE FUNCTION public.guard_string_job_strings()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_main          record;
  v_cross         record;
  v_main_shop     boolean := not new.main_customer_supplied;
  v_cross_shop    boolean := not new.cross_customer_supplied;
  v_check_main    boolean;
  v_check_cross   boolean;
  v_strings_moved boolean;
  v_new_price     numeric;
  v_old_price     numeric;
  v_moved         boolean;
begin
  -- Only entered jobs, and only writes by a signed-in user. A strung job's
  -- strings are refused by trg_guard_strung_job_strings.
  if auth.uid() is null or new.status <> 'entered' then
    return new;
  end if;

  -- A paid job's price was set by whose string it uses.
  if tg_op = 'UPDATE' and old.paid_sale_id is not null
     and (new.main_customer_supplied, new.cross_customer_supplied)
         is distinct from (old.main_customer_supplied, old.cross_customer_supplied) then
    raise exception 'This job is paid, so whose string it uses can''t change';
  end if;

  if (v_main_shop and new.main_product_id is null) or (v_cross_shop and new.cross_product_id is null) then
    raise exception 'Choose the mains and crosses strings from the catalog';
  end if;
  if new.main_tension is null or new.cross_tension is null then
    raise exception 'Enter the mains and crosses tension';
  end if;

  -- Availability is checked for shop strings the job doesn't already hold, and
  -- for both once it moves to another store.
  v_moved := tg_op = 'UPDATE' and new.location_id is distinct from old.location_id;
  v_check_main := v_main_shop
    and (tg_op = 'INSERT' or v_moved
         or (new.main_product_id is distinct from old.main_product_id
             and new.main_product_id is distinct from old.cross_product_id));
  v_check_cross := v_cross_shop
    and new.cross_product_id is distinct from new.main_product_id
    and (tg_op = 'INSERT' or v_moved
         or (new.cross_product_id is distinct from old.main_product_id
             and new.cross_product_id is distinct from old.cross_product_id));

  -- Each shop string's check locks it; take them in id order so two registers
  -- choosing the same pair of strings can't deadlock.
  if v_main_shop and v_cross_shop and new.cross_product_id < new.main_product_id then
    select * into v_cross from string_job_side(new.cross_product_id, new.id, v_check_cross, 'crosses', new.location_id);
    select * into v_main  from string_job_side(new.main_product_id,  new.id, v_check_main,  'mains', new.location_id);
  else
    if v_main_shop then
      select * into v_main from string_job_side(new.main_product_id, new.id, v_check_main, 'mains', new.location_id);
    else
      select s.brand, s.name, '{}'::jsonb as specs into v_main
        from customer_string_side(new.main_product_id, new.main_brand, new.main_string, 'mains') s;
    end if;
    if v_cross_shop then
      select * into v_cross from string_job_side(new.cross_product_id, new.id, v_check_cross, 'crosses', new.location_id);
    else
      select s.brand, s.name, '{}'::jsonb as specs into v_cross
        from customer_string_side(new.cross_product_id, new.cross_brand, new.cross_string, 'crosses') s;
    end if;
  end if;

  new.main_brand   := v_main.brand;
  new.main_string  := v_main.name;
  new.main_specs   := v_main.specs;
  new.cross_brand  := v_cross.brand;
  new.cross_string := v_cross.name;
  new.cross_specs  := v_cross.specs;

  -- Record the strings' catalog price when they're chosen (not on a
  -- tension-only edit, so later catalog price changes don't count). A
  -- customer's string has no product, so it adds nothing.
  v_strings_moved := tg_op = 'INSERT'
    or (new.main_product_id, new.cross_product_id) is distinct from (old.main_product_id, old.cross_product_id);
  if v_strings_moved then
    v_new_price := string_job_strings_price(new.main_product_id, new.cross_product_id);
    if tg_op = 'UPDATE' and old.paid_sale_id is not null
       and coalesce(current_setting('acestock.string_change_job', true), '') <> old.id::text then
      v_old_price := coalesce(old.strings_price, string_job_strings_price(old.main_product_id, old.cross_product_id));
      if v_new_price <> v_old_price then
        raise exception 'This job was paid for strings costing $%; the new strings cost $%. Use String change to settle the difference',
          to_char(v_old_price, 'FM999999990.00'), to_char(v_new_price, 'FM999999990.00');
      end if;
    end if;
    new.strings_price := v_new_price;
  end if;
  return new;
end;
$function$;
revoke all on function guard_string_job_strings() from public, anon, authenticated;

drop trigger if exists trg_guard_string_job_strings on string_jobs;
create trigger trg_guard_string_job_strings before insert or update of
  main_product_id, main_brand, main_string, main_specs, main_tension, cross_product_id, cross_brand, cross_string, cross_specs, cross_tension, main_customer_supplied, cross_customer_supplied,
  location_id
  on public.string_jobs
  for each row execute function guard_string_job_strings();

create or replace function move_string_job(p_job_id uuid, p_location_id uuid)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_job string_jobs%rowtype;
begin
  perform require_staff();
  if not exists (select 1 from locations where id = p_location_id and is_active) then
    raise exception 'Choose a store that''s in use' using errcode = '22023';
  end if;
  -- Completing the job locks it too, so its strings come out of one store.
  select * into v_job from string_jobs where id = p_job_id for update;
  if not found then
    raise exception 'Unknown string job %', p_job_id;
  end if;
  if v_job.status <> 'entered' then
    raise exception 'Only a job that hasn''t been strung yet can move to another store (this one is %)', v_job.status
      using errcode = '22023';
  end if;
  if v_job.location_id = p_location_id then
    return;
  end if;
  update string_jobs set location_id = p_location_id where id = p_job_id;
end;
$$;
revoke all on function move_string_job(uuid, uuid) from public, anon;
grant execute on function move_string_job(uuid, uuid) to authenticated;
comment on function move_string_job(uuid, uuid) is 'Move an unstrung job, and the strings it reserves, to another store (0155)';

CREATE OR REPLACE FUNCTION public.advance_string_job(p_job_id uuid, p_target_status text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_current  text;
  v_main     uuid;
  v_cross    uuid;
  v_paid     uuid;
  v_strung   text;
  v_location uuid;
begin
  perform require_staff();

  if p_target_status is null
     or p_target_status not in ('entered', 'complete', 'delivered', 'cancelled') then
    raise exception 'Invalid status "%"', p_target_status;
  end if;

  -- Lock the job so a second click (or register) waits, then sees this one's result.
  select status, main_product_id, cross_product_id, paid_sale_id, location_id,
         coalesce(nullif(trim(strung_by), ''), assigned_to)
    into v_current, v_main, v_cross, v_paid, v_location, v_strung
    from string_jobs where id = p_job_id
    for update;
  if not found then
    raise exception 'Unknown string job %', p_job_id;
  end if;

  if (v_current, p_target_status) not in (('entered', 'complete'), ('complete', 'delivered')) then
    raise exception 'Cannot move a string job from "%" to "%"', v_current, p_target_status;
  end if;
  if p_target_status = 'delivered' and v_paid is null then
    raise exception 'Take payment for this string job before marking it delivered';
  end if;
  if p_target_status = 'complete' and coalesce(trim(v_strung), '') = '' then
    raise exception 'Record who strung it before marking it complete';
  end if;

  update string_jobs
    set status       = p_target_status,
        strung_by    = case when p_target_status = 'complete'  then v_strung   else strung_by end,
        completed_at = case when p_target_status = 'complete'  then now()      else completed_at end,
        completed_by = case when p_target_status = 'complete'  then auth.uid() else completed_by end,
        delivered_at = case when p_target_status = 'delivered' then now()      else delivered_at end,
        delivered_by = case when p_target_status = 'delivered' then auth.uid() else delivered_by end
  where id = p_job_id
    and status = v_current;

  -- Consume one unit of each distinct catalog string the job used, at the
  -- job's store.
  if p_target_status = 'complete' then
    insert into inventory_txns (txn_type, product_id, qty, note, location_id)
    select 'consume', pid, -1, 'String job completed', v_location
    from (
      select distinct pid
      from (values (v_main), (v_cross)) as t(pid)
      where pid is not null
    ) d;
  end if;

  return p_target_status;
end;
$function$;

-- 2. Demos ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.check_out_demo(p_unit_id uuid, p_customer_id uuid, p_due_back_at timestamp with time zone DEFAULT NULL::timestamp with time zone, p_deposit_note text DEFAULT NULL::text, p_note text DEFAULT NULL::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_status   text;
  v_name     text;
  v_due      timestamptz;
  v_deposit  text := nullif(btrim(coalesce(p_deposit_note, '')), '');
  v_note     text := nullif(btrim(coalesce(p_note, '')), '');
  v_problem  text;
  v_loan     demo_loans%rowtype;
  v_at       uuid;
begin
  perform require_staff();

  select btrim(concat_ws(' ', first_name, last_name)) into v_name from customers where id = p_customer_id;
  if not found then
    raise exception 'Pick the customer borrowing the demo';
  end if;
  if char_length(coalesce(v_deposit, '')) > 200 or char_length(coalesce(v_note, '')) > 200 then
    raise exception 'Keep each note to 200 characters';
  end if;

  v_due := coalesce(p_due_back_at,
                    now() + make_interval(days => coalesce((select demo_loan_days from settings where id), 3)));
  v_problem := demo_due_problem(v_due);
  if v_problem is not null then
    raise exception '%', v_problem;
  end if;

  select status, location_id into v_status, v_at from product_units where id = p_unit_id for update;
  if not found then
    raise exception 'Unknown unit %', p_unit_id;
  end if;
  if v_status = 'assigned' then
    raise exception 'This frame is already out on demo';
  end if;
  if v_status <> 'demo' then
    raise exception 'Only a frame in the demo fleet can be lent (this one is %)', replace(v_status, '_', ' ');
  end if;
  if v_at <> current_location_id() then
    raise exception 'This frame is recorded at %: transfer it here before lending it',
      (select name from locations where id = v_at);
  end if;

  insert into demo_loans (product_unit_id, customer_id, due_back_at, deposit_note, note, out_by)
  values (p_unit_id, p_customer_id, v_due, v_deposit, v_note, auth.uid())
  returning * into v_loan;

  perform set_config('acestock.unit_status_reason',
                     format('Lent to %s (D%s)', coalesce(nullif(v_name, ''), 'a customer'), v_loan.loan_number), true);
  update product_units set status = 'assigned', customer_id = p_customer_id, updated_at = now() where id = p_unit_id;
  perform set_config('acestock.unit_status_reason', '', true);
  return v_loan.id;
end;
$function$;

CREATE OR REPLACE FUNCTION public.check_in_demo(p_loan_id uuid, p_status text DEFAULT 'demo'::text, p_reason text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_loan   demo_loans%rowtype;
  v_status text := coalesce(nullif(p_status, ''), 'demo');
  v_reason text := nullif(btrim(coalesce(p_reason, '')), '');
begin
  perform require_staff();

  if v_status not in ('demo', 'retired') then
    raise exception 'A demo comes back to the demo fleet or is retired (not "%")', v_status;
  end if;
  if char_length(coalesce(v_reason, '')) > 200 then
    raise exception 'Keep the reason to 200 characters';
  end if;

  select * into v_loan from demo_loans where id = p_loan_id for update;
  if not found then
    raise exception 'Unknown demo loan %', p_loan_id;
  end if;
  if v_loan.back_at is not null then
    raise exception 'Demo D% has already been checked in', v_loan.loan_number;
  end if;
  perform 1 from product_units where id = v_loan.product_unit_id for update;

  update demo_loans
     set back_at = now(), back_by = auth.uid(), back_status = v_status, back_reason = v_reason
   where id = p_loan_id;

  perform set_config('acestock.unit_status_reason',
                     coalesce(v_reason || format(' (back from D%s)', v_loan.loan_number),
                              format('Back from D%s', v_loan.loan_number)), true);
  update product_units set status = v_status, customer_id = null, location_id = current_location_id(), updated_at = now()
   where id = v_loan.product_unit_id;
  perform set_config('acestock.unit_status_reason', '', true);
  return v_status;
end;
$function$;

-- 3. What customers see ----------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.receipt_email_content(p_sale_id uuid, p_time_zone text DEFAULT 'UTC'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_sale        sales%rowtype;
  v_settings    settings%rowtype;
  v_zone        text := 'UTC';
  v_number      text := upper(left(replace(p_sale_id::text, '-', ''), 8));
  v_customer    text;
  v_served_by   text;
  v_address     text[];
  v_head        text[];
  v_line        record;
  v_label       text;
  v_note        text;
  v_parts       text[];
  v_line_html   text := '';
  v_line_text   text[] := '{}';
  v_saved       numeric := 0;
  v_ticket_note text;
  v_totals      text[][] := '{}';  -- {label, value, strong}
  v_payment     record;
  v_refunded    numeric;
  v_cards       text[][] := '{}';  -- {label, balance}
  v_totals_html text := '';
  v_cards_html  text := '';
  v_text        text[] := '{}';
  v_html        text;
  i             integer;
begin
  select * into v_sale from sales where id = p_sale_id;
  if not found then
    raise exception 'Unknown sale %', p_sale_id;
  end if;
  select * into v_settings from settings where id;
  if exists (select 1 from pg_timezone_names where name = p_time_zone) then
    v_zone := p_time_zone;
  end if;

  select nullif(btrim(c.first_name || ' ' || coalesce(c.last_name, '')), '') into v_customer
    from customers c where c.id = v_sale.customer_id;
  select nullif(split_part(btrim(p.email), '@', 1), '') into v_served_by
    from profiles p where p.id = v_sale.user_id;
  select coalesce(array_agg(btrim(l) order by n), '{}') into v_address
    from unnest(string_to_array(coalesce(location_address(v_sale.location_id), ''), E'\n')) with ordinality as a(l, n)
   where btrim(l) <> '';
  v_head := array['Receipt ' || v_number,
                  to_char(v_sale.sold_at at time zone v_zone, 'Mon FMDD, YYYY, FMHH12:MI AM')]
            || case when v_served_by is not null then array['Served by ' || v_served_by] else '{}'::text[] end
            || case when v_customer is not null then array['Customer: ' || v_customer] else '{}'::text[] end;

  -- Lines, in the order they were rung up.
  for v_line in
    select sl.*, gc.code as card_code, p.brand, p.name as product_name, p.attributes
      from sale_lines sl
      left join gift_cards gc on gc.id = sl.gift_card_id
      left join products p on p.id = sl.product_id
     where sl.sale_id = p_sale_id
     order by sl.created_at, sl.ctid
  loop
    v_label := case
      when v_line.card_code is not null then 'Gift card ' || mask_gift_card_code(v_line.card_code)
      when v_line.product_name is not null then
        array_to_string(array_remove(array[nullif(v_line.brand, ''), v_line.product_name]
          || coalesce((select array_agg(value) from jsonb_each_text(coalesce(v_line.attributes, '{}'::jsonb))
                        where value is not null and value <> ''), '{}'), null), ' ')
      when v_line.kind = 'string_change' then 'String change'
      else 'Stringing' end;

    v_note := null;
    if v_line.price_before_discount is not null
       and round(v_line.price_before_discount, 2) <> round(v_line.unit_price, 2) then
      v_parts := '{}';
      if coalesce(v_line.line_discount, 0) <> 0 then
        v_parts := v_parts || array_to_string(array_remove(array[receipt_discount_words(v_line.line_discount),
                                                                  nullif(v_line.discount_reason, '')], null), ' · ');
      end if;
      if round(coalesce(v_line.ticket_discount_each, 0), 2) > 0 then
        v_parts := v_parts || 'ticket discount'::text;
      end if;
      v_note := receipt_dollars(v_line.price_before_discount) || ' → ' || receipt_dollars(v_line.unit_price)
                || coalesce(' · ' || nullif(array_to_string(v_parts, ' + '), ''), '');
      v_saved := v_saved + v_line.qty * (round(v_line.price_before_discount, 2) - round(v_line.unit_price, 2));
    end if;

    v_line_html := v_line_html || format(
      E'<tr style="vertical-align:top;border-bottom:1px solid #cbd5e1;">\n'
      || E'<td style="padding:4px 0;">%s%s</td>\n'
      || E'<td style="padding:4px 0;text-align:right;white-space:nowrap;">%s</td>\n'
      || E'<td style="padding:4px 0;text-align:right;white-space:nowrap;">%s</td>\n'
      || E'<td style="padding:4px 0;text-align:right;white-space:nowrap;">%s</td></tr>\n',
      html_escape(v_label),
      coalesce('<div style="font-size:12px;color:#475569;">' || html_escape(v_note) || '</div>', ''),
      v_line.qty, receipt_dollars(v_line.unit_price), receipt_dollars(v_line.qty * round(v_line.unit_price, 2)));
    v_line_text := v_line_text || v_label
      || (rpad('  ' || v_line.qty || ' × ' || receipt_dollars(v_line.unit_price),
               greatest(char_length('  ' || v_line.qty || ' × ' || receipt_dollars(v_line.unit_price)) + 1,
                        44 - char_length(receipt_dollars(v_line.qty * round(v_line.unit_price, 2)))))
          || receipt_dollars(v_line.qty * round(v_line.unit_price, 2)))
      || case when v_note is not null then array['  ' || v_note] else '{}'::text[] end;
  end loop;

  -- Totals, as the printed receipt shows them.
  if coalesce(v_sale.ticket_discount, 0) <> 0 then
    v_ticket_note := array_to_string(array_remove(array[receipt_discount_words(v_sale.ticket_discount, 'the ticket'),
                                                        nullif(v_sale.ticket_discount_reason, '')], null), ' · ');
  end if;
  if v_saved > 0 then
    v_totals := v_totals || array[[coalesce('You saved (incl. ' || v_ticket_note || ')', 'You saved'),
                                   receipt_dollars(v_saved), '']];
  end if;
  v_totals := v_totals
    || array[['Subtotal', receipt_dollars(v_sale.subtotal), '']]
    || array[[case when v_sale.tax_exempt_id is not null then 'Tax exempt · ' || v_sale.tax_exempt_id
                   else 'Tax (' || trim(trailing '.' from trim(trailing '0' from to_char(coalesce(v_sale.tax_rate, 0), 'FM999990.0000'))) || '%)' end,
              receipt_dollars(v_sale.tax), '']]
    || array[['Total', receipt_dollars(round(v_sale.subtotal, 2) + round(v_sale.tax, 2)), 'strong']];
  for v_payment in
    select sp.method, sp.amount, sp.check_number, b.code as card_code
      from sale_payments sp
      left join gift_card_balance b on b.gift_card_id = sp.gift_card_id
     where sp.sale_id = p_sale_id
     order by sp.created_at, sp.ctid
  loop
    v_totals := v_totals || array[[
      case when v_payment.card_code is not null then 'Gift card ' || mask_gift_card_code(v_payment.card_code)
           when v_payment.method = 'exchange' then 'Exchange credit'
           when v_payment.method = 'check' and v_payment.check_number is not null then 'Check #' || v_payment.check_number
           else coalesce((jsonb_build_object('cash', 'Cash', 'credit', 'Credit', 'gift_card', 'Gift Card',
                                             'store_credit', 'Store Credit', 'check', 'Check') ->> v_payment.method),
                         v_payment.method) end,
      receipt_dollars(v_payment.amount), '']];
  end loop;
  select sum(round(subtotal, 2) + round(tax, 2)) into v_refunded from refunds where sale_id = p_sale_id;
  if coalesce(v_refunded, 0) > 0 then
    v_totals := v_totals || array[['Refunded since', '−' || receipt_dollars(v_refunded), '']];
  end if;

  -- Each gift card the sale loaded or paid with, once, and what's left on it.
  select coalesce(array_agg(array['Gift card ' || mask_gift_card_code(b.code) || ' balance', receipt_dollars(b.balance)]
                            order by u.first_seen), '{}')
    into v_cards
    from (select gift_card_id, min(seen) as first_seen
            from (select sl.gift_card_id, row_number() over (order by sl.created_at, sl.ctid) as seen
                    from sale_lines sl where sl.sale_id = p_sale_id and sl.gift_card_id is not null
                  union all
                  select sp.gift_card_id, 100000 + row_number() over (order by sp.created_at, sp.ctid)
                    from sale_payments sp where sp.sale_id = p_sale_id and sp.gift_card_id is not null) t
           group by gift_card_id) u
    join gift_card_balance b on b.gift_card_id = u.gift_card_id;

  for i in 1 .. coalesce(array_length(v_totals, 1), 0) loop
    v_totals_html := v_totals_html || format(
      E'<tr%s><td style="padding:2px 16px 2px 0;">%s</td><td style="padding:2px 0;text-align:right;white-space:nowrap;">%s</td></tr>\n',
      case when v_totals[i][3] = 'strong' then ' style="font-weight:bold;"' else '' end,
      html_escape(v_totals[i][1]), html_escape(v_totals[i][2]));
  end loop;
  for i in 1 .. coalesce(array_length(v_cards, 1), 0) loop
    v_cards_html := v_cards_html || format(
      E'<tr><td style="padding:2px 16px 2px 0;">%s</td><td style="text-align:right;white-space:nowrap;">%s</td></tr>\n',
      html_escape(v_cards[i][1]), html_escape(v_cards[i][2]));
  end loop;

  v_html := format(
    E'<!doctype html>\n'
    || E'<html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>Receipt %s</title></head>\n'
    || E'<body style="margin:0;padding:16px;background:#ffffff;color:#000000;font-family:Helvetica,Arial,sans-serif;font-size:14px;">\n'
    || E'<div style="max-width:640px;margin:0 auto;">\n'
    || E'<table role="presentation" style="width:100%%;border-collapse:collapse;margin-bottom:20px;"><tr>\n'
    || E'<td style="vertical-align:top;">%s%s</td>\n'
    || E'<td style="vertical-align:top;text-align:right;">%s</td>\n'
    || E'</tr></table>\n'
    || E'<table style="width:100%%;border-collapse:collapse;">\n'
    || E'<thead><tr style="border-bottom:1px solid #000;text-align:left;">\n'
    || '<th style="padding:4px 0;">Item</th><th style="padding:4px 0;text-align:right;white-space:nowrap;">Qty</th>'
    || '<th style="padding:4px 0;text-align:right;white-space:nowrap;">Each</th>'
    || E'<th style="padding:4px 0;text-align:right;white-space:nowrap;">Total</th>\n'
    || E'</tr></thead>\n<tbody>\n%s</tbody></table>\n'
    || E'<table role="presentation" style="margin:16px 0 0 auto;border-collapse:collapse;">\n%s</table>\n'
    || E'%s%s</div>\n</body></html>',
    v_number,
    coalesce('<h1 style="font-size:22px;margin:0 0 4px;">' || html_escape(nullif(btrim(v_settings.shop_name), '')) || '</h1>', ''),
    (select coalesce(string_agg('<div>' || html_escape(l) || '</div>', '' order by n), '')
       from unnest(v_address) with ordinality as a(l, n)),
    (select string_agg('<div>' || html_escape(l) || '</div>', '' order by n)
       from unnest(v_head) with ordinality as a(l, n)),
    v_line_html,
    v_totals_html,
    case when v_cards_html <> '' then
      E'<table role="presentation" style="margin:12px 0 0 auto;border-collapse:collapse;">\n' || v_cards_html || E'</table>\n'
    else '' end,
    case when v_settings.return_policy is not null or v_settings.receipt_footer is not null then
      E'<div style="border-top:1px solid #000;margin-top:20px;padding-top:12px;">\n'
      || coalesce('<p style="white-space:pre-line;margin:0 0 8px;">' || html_escape(v_settings.return_policy) || E'</p>\n', '')
      || coalesce('<p style="font-weight:bold;margin:0;">' || html_escape(v_settings.receipt_footer) || E'</p>\n', '')
      || E'</div>\n'
    else '' end);

  -- The plain-text copy: label and amount on one 44-character line.
  if nullif(btrim(v_settings.shop_name), '') is not null then
    v_text := v_text || btrim(v_settings.shop_name);
  end if;
  v_text := v_text || v_address || ''::text || v_head || ''::text || v_line_text || ''::text;
  for i in 1 .. coalesce(array_length(v_totals, 1), 0) loop
    v_text := v_text || (rpad(v_totals[i][1], greatest(char_length(v_totals[i][1]) + 1, 44 - char_length(v_totals[i][2])))
                         || v_totals[i][2]);
  end loop;
  if coalesce(array_length(v_cards, 1), 0) > 0 then
    v_text := v_text || ''::text;
    for i in 1 .. array_length(v_cards, 1) loop
      v_text := v_text || (rpad(v_cards[i][1], greatest(char_length(v_cards[i][1]) + 1, 44 - char_length(v_cards[i][2])))
                           || v_cards[i][2]);
    end loop;
  end if;
  if v_settings.return_policy is not null then
    v_text := v_text || ''::text || v_settings.return_policy;
  end if;
  if v_settings.receipt_footer is not null then
    v_text := v_text || ''::text || v_settings.receipt_footer;
  end if;

  return jsonb_build_object('text', array_to_string(v_text, E'\n'), 'html', v_html);
end;
$function$;

CREATE OR REPLACE FUNCTION public.job_status_for_link(p_token text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_job      string_jobs%rowtype;
  v_customer customers%rowtype;
  v_racket   customer_rackets%rowtype;
  v_settings settings%rowtype;
  v_closed   timestamptz;
  v_open     boolean;
  v_group_cut numeric;
  v_balance  numeric;
begin
  if p_token is null or p_token !~ '^[A-Za-z0-9_-]{22}$' then
    return null;
  end if;
  select * into v_settings from settings where id;
  if nullif(btrim(v_settings.status_link_base_url), '') is null then
    return null;
  end if;
  select * into v_job from string_jobs where status_token = p_token;
  if not found then
    return null;
  end if;
  v_closed := case v_job.status
                when 'delivered' then v_job.delivered_at
                -- Not updated_at: any later edit would keep the link alive (0139).
                when 'cancelled' then coalesce(v_job.cancelled_at, v_job.refunded_at, v_job.entered_at)
              end;
  if v_closed is not null and v_closed < now() - make_interval(days => v_settings.status_link_days) then
    return null;
  end if;
  select * into v_racket from customer_rackets where id = v_job.customer_racket_id;
  select * into v_customer from customers where id = v_racket.customer_id;
  v_open := v_job.status <> 'cancelled' and v_job.paid_sale_id is null;
  -- What's owed at the customer's best group labour price (0139), as the
  -- register would charge it.
  select max(greatest(0, coalesce(v_job.labor_price, 0) - g.stringing_labor_price)) into v_group_cut
    from customer_group_members m join customer_groups g on g.id = m.group_id
   where m.customer_id = v_customer.id and g.is_active and g.stringing_labor_price is not null;
  v_balance := case when v_open then greatest(0, coalesce(v_job.price, 0) - least(coalesce(v_job.price, 0), coalesce(v_group_cut, 0)))
                    else 0 end;

  return jsonb_build_object(
    'shop_name',     coalesce(nullif(btrim(v_settings.shop_name), ''), 'the shop'),
    'shop_address',  nullif(btrim(location_address(v_job.location_id)), ''),
    'time_zone',     v_settings.time_zone,
    'job_number',    'J' || v_job.job_number,
    'first_name',    v_customer.first_name,
    'racquet',       coalesce(nullif(btrim(concat_ws(' ', v_racket.brand, v_racket.model)), ''), 'Racquet'),
    'status',        v_job.status,
    'is_rush',       v_job.is_rush,
    'promised_at',   v_job.promised_at,
    'entered_at',    v_job.entered_at,
    'completed_at',  v_job.completed_at,
    'delivered_at',  v_job.delivered_at,
    'mains',         jsonb_build_object(
                       'string',            nullif(btrim(concat_ws(' ', v_job.main_brand, v_job.main_string)), ''),
                       'tension',           v_job.main_tension,
                       'customer_supplied', v_job.main_customer_supplied),
    'crosses',       jsonb_build_object(
                       'string',            nullif(btrim(concat_ws(' ', v_job.cross_brand, v_job.cross_string)), ''),
                       'tension',           v_job.cross_tension,
                       'customer_supplied', v_job.cross_customer_supplied),
    'price',         v_job.price,
    'paid',          v_job.paid_sale_id is not null,
    'refunded',      v_job.refunded_at is not null,
    'balance_due',   v_balance,
    'plus_tax',      v_open and v_balance > 0 and coalesce(v_settings.tax_stringing, false)
                       and location_tax_rate(v_job.location_id) > 0 and not coalesce(v_customer.tax_exempt, false))
    || case when (select count(*) from locations) > 1
            then jsonb_build_object('store_name', (select name from locations where id = v_job.location_id))
            else '{}'::jsonb end;
end;
$function$;

CREATE OR REPLACE FUNCTION public.job_ready_values(p_job_id uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select jsonb_build_object(
           'first_name',  c.first_name,
           'last_name',   c.last_name,
           'job_number',  'J' || j.job_number,
           'racquet',     coalesce(nullif(btrim(concat_ws(' ', r.brand, r.model)), ''), 'racquet'),
           'shop_name',   coalesce(nullif(btrim(s.shop_name), ''), 'the shop'),
           'store',       (select l.name from locations l where l.id = j.location_id),
           'status_link', coalesce(job_status_link(j.status_token), ''))
    from string_jobs j
    join customer_rackets r on r.id = j.customer_racket_id
    join customers c on c.id = r.customer_id
    cross join settings s
   where j.id = p_job_id
$function$;
