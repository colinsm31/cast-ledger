-- =============================================================================
-- 0139_customer_experience_review_fixes.sql — Phase 6B code review fixes
-- (AceStock)
--
-- 1. Group prices and the staff limit (review #1). The group's cut came off
--    the typed price, and the limit was measured off the list price less that
--    cut: typing a higher price made the cut bigger and the limit blind, so a
--    100% ticket discount went through without an admin. Now the cut comes off
--    the catalog price (never more than the line), and the limit measures what
--    staff took off the catalog price with the group's cut added back.
-- 2. Ready messages with links off (#5). Leaving out the {status_link} line
--    emptied a one-line text or subject. Now, if leaving the line out would
--    leave nothing, only the placeholder is taken out; an empty message is
--    never queued and an empty subject gets a plain one.
-- 3. Status links (#10):
--    • a cancelled job's link runs from cancelled_at, else entered_at (not
--      updated_at, which any later edit, and 0135's backfill, moved);
--    • the balance shown is at the customer's best group labour price, as the
--      register would charge it;
--    • a token typed into a new job by a signed-in user is replaced with a
--      fresh one;
--    • the shop's address may end in /status (not doubled), and its http(s)
--      check ignores case.
-- Otherwise as group_line_price, sale_totals 0138; ready_template,
-- queue_job_ready, job_status_link, job_status_for_link 0135.
-- Re-runnable.
-- =============================================================================

alter table settings drop constraint if exists ck_settings_status_link;
alter table settings add constraint ck_settings_status_link check (
  (status_link_base_url is null
   or (status_link_base_url ~* '^https?://[^\s/?#]+(/[^\s?#]*)?$'
       and char_length(status_link_base_url) <= 200))
  and status_link_days between 1 and 365
);

-- A new job always gets its own token, whatever a signed-in caller sent.
create or replace function set_new_job_status_token()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
begin
  if current_user in ('authenticated', 'anon') then
    new.status_token := new_status_token();
  end if;
  return new;
end;
$$;
revoke all on function set_new_job_status_token() from public, anon, authenticated;
drop trigger if exists trg_new_job_status_token on string_jobs;
create trigger trg_new_job_status_token before insert on string_jobs
  for each row execute function set_new_job_status_token();

-- -----------------------------------------------------------------------------
-- group_line_price
-- -----------------------------------------------------------------------------
create or replace function group_line_price(p_line jsonb, p_customer_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_group_id uuid := nullif(p_line->>'group_id', '')::uuid;
  v_group    customer_groups%rowtype;
  v_price    numeric;
  v_labor    numeric;
  v_list     numeric;
  v_each     numeric;
  v_entered  numeric;
begin
  if v_group_id is null then
    return null;
  end if;
  if nullif(p_line->>'gift_card_id', '') is not null then
    raise exception 'A gift card sale can''t have a group price';
  end if;
  select * into v_group from customer_groups where id = v_group_id;
  if not found then
    raise exception 'That group is no longer on file: take the group price off and try again';
  end if;
  if not v_group.is_active then
    raise exception '% is no longer active: take the group price off and try again', v_group.name;
  end if;
  if p_customer_id is null
     or not exists (select 1 from customer_group_members m
                     where m.group_id = v_group_id and m.customer_id = p_customer_id) then
    raise exception 'The customer on this ticket isn''t in %: take the group price off and try again', v_group.name;
  end if;

  v_price := (p_line->>'unit_price')::numeric;
  if nullif(p_line->>'product_id', '') is not null then
    -- Off the catalog price, never the typed one, so typing a higher price
    -- can't make the group take more off (0139); and never more than the line.
    select sell_price into v_list from products where id = nullif(p_line->>'product_id', '')::uuid;
    v_entered := v_group.product_discount_percent / 100;
    v_each := least(v_price, discount_each(coalesce(v_list, v_price), v_entered));
    if v_each <> discount_each(coalesce(v_list, v_price), v_entered) then
      v_entered := case when v_each > 1 then v_each when v_price > 0 then round(v_each / v_price, 4) end;
    end if;
  elsif nullif(p_line->>'string_job_id', '') is not null and v_group.stringing_labor_price is not null then
    select labor_price into v_labor from string_jobs where id = nullif(p_line->>'string_job_id', '')::uuid;
    v_each := least(v_price, greatest(0, coalesce(v_labor, 0) - v_group.stringing_labor_price));
    v_entered := case when v_each > 1 then v_each when v_price > 0 then round(v_each / v_price, 4) end;
  else
    v_each := 0;
  end if;
  if v_each <= 0 then
    return null;
  end if;
  if coalesce(nullif(p_line->>'discount', '')::numeric, 0) <> 0 then
    raise exception 'A line with a group price can''t take another line discount: take the group price off, or use a ticket discount';
  end if;
  return jsonb_build_object('group_id', v_group.id, 'each', v_each, 'entered', v_entered,
                            'reason', 'Group: ' || v_group.name);
end;
$function$;

-- -----------------------------------------------------------------------------
-- sale_totals
-- -----------------------------------------------------------------------------
create or replace function sale_totals(p_lines jsonb, p_ticket jsonb DEFAULT NULL::jsonb, p_tax_exempt boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_rate        numeric;
  v_tax_string  boolean;
  v_cap         numeric;
  v_line        jsonb;
  v_qty         integer;
  v_price       numeric;
  v_line_each   numeric;
  v_ticket_each numeric;
  v_unit        numeric;
  v_line_total  numeric;
  v_taxed       boolean;
  v_list        numeric;
  v_changed     boolean;
  v_eligible    boolean;
  v_base        numeric;
  v_percent     numeric;
  v_ticket      numeric := nullif(nullif(p_ticket->>'discount', '')::numeric, 0);
  v_ticket_dollars boolean := false;
  v_after_line  numeric := 0;
  v_lines       jsonb := '[]'::jsonb;
  v_subtotal    numeric := 0;
  v_taxable     numeric := 0;
  v_discounts   numeric := 0;
  v_max_percent numeric := 0;
  v_tax         numeric;
  -- Group pricing (0138): the ticket's customer, as the caller passed it.
  v_customer    uuid := nullif(p_ticket->>'customer_id', '')::uuid;
  v_group       jsonb;
  v_group_each  numeric;
begin
  select tax_rate, tax_stringing, staff_discount_cap into v_rate, v_tax_string, v_cap from settings where id = true;
  -- A tax-exempt customer pays no tax on anything.
  v_rate       := case when coalesce(p_tax_exempt, false) then 0 else coalesce(v_rate, 0) end;
  v_tax_string := coalesce(v_tax_string, false);

  -- What the eligible items cost after their line discounts: the base a
  -- dollar ticket discount is spread over.
  for v_line in select value from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb))
  loop
    v_group := group_line_price(v_line, v_customer);
    if nullif(v_line->>'gift_card_id', '') is null then
      v_price := (v_line->>'unit_price')::numeric;
      v_after_line := v_after_line
        + (v_line->>'qty')::integer * (v_price - coalesce((v_group->>'each')::numeric,
                                                          discount_each(v_price, nullif(v_line->>'discount', '')::numeric)));
    elsif coalesce(nullif(v_line->>'discount', '')::numeric, 0) <> 0 then
      raise exception 'A gift card sale can''t be discounted';
    end if;
  end loop;

  if v_ticket is not null and v_ticket > 1 then
    if v_ticket <> round(v_ticket, 2) then
      raise exception 'A dollar discount must be in whole cents';
    end if;
    if v_ticket > v_after_line then
      raise exception 'A $% ticket discount is more than the $% of items it applies to',
        to_char(v_ticket, 'FM999999990.00'), to_char(v_after_line, 'FM999999990.00');
    end if;
    v_ticket_dollars := true;
  elsif v_ticket is not null and v_ticket < 0 then
    raise exception 'A discount can''t be negative';
  end if;

  for v_line in select value from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) with ordinality order by ordinality
  loop
    v_qty      := (v_line->>'qty')::integer;
    v_price    := (v_line->>'unit_price')::numeric;
    v_eligible := nullif(v_line->>'gift_card_id', '') is null;
    v_line_each   := 0;
    v_ticket_each := 0;
    v_group       := group_line_price(v_line, v_customer);
    v_group_each  := coalesce((v_group->>'each')::numeric, 0);
    if v_eligible then
      v_line_each := coalesce((v_group->>'each')::numeric, discount_each(v_price, nullif(v_line->>'discount', '')::numeric));
      v_ticket_each := case
        when v_ticket is null then 0
        -- Multiply before dividing, so an exact half cent rounds up as it should.
        when v_ticket_dollars then round((v_price - v_line_each) * v_ticket / v_after_line, 2)
        else discount_each(v_price - v_line_each, v_ticket)
      end;
    end if;
    v_unit       := v_price - v_line_each - v_ticket_each;
    v_line_total := v_qty * v_unit;
    v_taxed := case
      when nullif(v_line->>'product_id', '') is not null then true
      when nullif(v_line->>'string_job_id', '') is not null then v_tax_string
      else false
    end;
    v_list := case
      when nullif(v_line->>'product_id', '') is not null then
        (select sell_price from products where id = nullif(v_line->>'product_id', '')::uuid)
      when nullif(v_line->>'string_job_id', '') is not null then
        (select price from string_jobs where id = nullif(v_line->>'string_job_id', '')::uuid)
    end;
    v_changed := v_list is not null and v_price <> v_list;
    v_base    := coalesce(v_list, v_price);
    -- The staff limit counts what staff took off the catalog price: the
    -- group's own discount is added back before measuring (0139).
    v_percent := case when v_base > 0
                      then greatest(0, round((v_base - (v_unit + v_group_each)) / v_base * 100, 2))
                      else 0 end;
    v_lines := v_lines || jsonb_build_array(jsonb_build_object(
      'line_total',            v_line_total,
      'taxable',               v_taxed,
      'list_price',            v_list,
      'price_changed',         v_changed,
      'price_reason',          case when v_changed then nullif(trim(v_line->>'price_reason'), '') end,
      'price_before_discount', v_price,
      'line_discount_each',    v_line_each,
      'ticket_discount_each',  v_ticket_each,
      'unit_price',            v_unit,
      'discount_reason',       case
                                 when v_group is not null then v_group->>'reason'
                                 when v_line_each > 0 then nullif(trim(v_line->>'discount_reason'), '')
                               end,
      'discount_percent',      v_percent,
      'line_discount',         case when v_group is not null then (v_group->>'entered')::numeric
                                    else nullif(nullif(v_line->>'discount', '')::numeric, 0) end,
      'customer_group_id',     v_group->>'group_id',
      'group_discount_each',   v_group_each));
    v_subtotal    := v_subtotal + v_line_total;
    v_discounts   := v_discounts + v_qty * (v_line_each + v_ticket_each);
    v_max_percent := greatest(v_max_percent, v_percent);
    if v_taxed then v_taxable := v_taxable + v_line_total; end if;
  end loop;

  v_tax := round(v_taxable * v_rate / 100.0, 2);
  return jsonb_build_object(
    'lines',                  v_lines,
    'subtotal',               v_subtotal,
    'taxable',                v_taxable,
    'tax_rate',               v_rate,
    'tax',                    v_tax,
    'total',                  v_subtotal + v_tax,
    'discount_total',         v_discounts,
    'ticket_discount_reason', case when v_ticket is not null then nullif(trim(p_ticket->>'discount_reason'), '') end,
    'max_discount_percent',   v_max_percent,
    'staff_discount_cap',     coalesce(v_cap, 100),
    'tax_exempt',             coalesce(p_tax_exempt, false)
  );
end;
$function$;

-- -----------------------------------------------------------------------------
-- ready_template
-- -----------------------------------------------------------------------------
create or replace function ready_template(p_template text, p_link text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select case
    when nullif(p_link, '') is not null then coalesce(p_template, '')
    -- Lines with the link are left out; if that leaves nothing (a one-line
    -- text or subject), only the placeholder is taken out (0139).
    when btrim(regexp_replace(coalesce(p_template, ''), '[^\n]*\{status_link\}[^\n]*(\n|$)', '', 'g')) <> ''
      then regexp_replace(coalesce(p_template, ''), '[^\n]*\{status_link\}[^\n]*(\n|$)', '', 'g')
    else btrim(replace(coalesce(p_template, ''), '{status_link}', ''))
  end
$function$;

-- -----------------------------------------------------------------------------
-- queue_job_ready
-- -----------------------------------------------------------------------------
create or replace function queue_job_ready()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_customer customers%rowtype;
  v_values   jsonb;
  v_settings settings%rowtype;
  v_link     text;
  v_subject  text;
  v_body     text;
begin
  if new.status <> 'complete' or old.status = 'complete' then
    return null;
  end if;
  select c.* into v_customer
    from customer_rackets r join customers c on c.id = r.customer_id
   where r.id = new.customer_racket_id;
  if not found or not v_customer.is_active then
    return null;
  end if;
  select * into v_settings from settings where id;
  v_values := job_ready_values(new.id);
  v_link := v_values->>'status_link';

  -- A message that comes out empty isn't queued; an empty subject gets a
  -- plain one (0139).
  if v_customer.email_opt_in and is_valid_email(v_customer.email) then
    v_subject := coalesce(nullif(btrim(render_template(ready_template(v_settings.ready_email_subject, v_link), v_values)), ''),
                          'Your racquet is ready');
    v_body := render_template(ready_template(v_settings.ready_email_body, v_link), v_values);
    if btrim(v_body) <> '' then
      insert into notifications (kind, channel, customer_id, string_job_id, to_address, subject, body)
      values ('job_ready', 'email', v_customer.id, new.id, btrim(v_customer.email), v_subject, v_body);
    end if;
  end if;
  if v_customer.sms_opt_in and phone_e164(v_customer.phone_number) is not null then
    v_body := render_template(ready_template(v_settings.ready_sms_body, v_link), v_values);
    if btrim(v_body) <> '' then
      insert into notifications (kind, channel, customer_id, string_job_id, to_address, body)
      values ('job_ready', 'sms', v_customer.id, new.id, phone_e164(v_customer.phone_number), v_body);
    end if;
  end if;
  return null;
end;
$function$;

-- -----------------------------------------------------------------------------
-- job_status_link
-- -----------------------------------------------------------------------------
create or replace function job_status_link(p_token text)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- An address typed with /status on the end isn't doubled (0139).
  select regexp_replace(rtrim(btrim(s.status_link_base_url), '/'), '/status$', '', 'i') || '/status/' || p_token
    from settings s
   where s.id and nullif(btrim(s.status_link_base_url), '') is not null
$function$;

-- -----------------------------------------------------------------------------
-- job_status_for_link
-- -----------------------------------------------------------------------------
create or replace function job_status_for_link(p_token text)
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
    'shop_address',  nullif(btrim(v_settings.shop_address), ''),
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
                       and v_settings.tax_rate > 0 and not coalesce(v_customer.tax_exempt, false));
end;
$function$;

revoke all on function group_line_price(jsonb, uuid) from public, anon, authenticated;
revoke all on function sale_totals(jsonb, jsonb, boolean) from public, anon, authenticated;
revoke all on function ready_template(text, text) from public, anon;
grant execute on function ready_template(text, text) to authenticated;
revoke all on function queue_job_ready() from public, anon, authenticated;
revoke all on function job_status_link(text) from public, anon;
grant execute on function job_status_link(text) to authenticated;
revoke all on function job_status_for_link(text) from public, anon, authenticated;
grant execute on function job_status_for_link(text) to service_role;
