-- =============================================================================
-- 0158_store_names_only_with_several.sql — a closed store doesn't bring back
-- store names (AceStock, Phase 6D, second review of part A)
--
-- A shop names stores (on the status page, in a "none available" message,
-- on the drawers of the all-stores report) only while more than one is in
-- use. These three counted closed stores too, so a shop that closed its
-- second store would show store names again. Now they count stores in use,
-- like report_day's admin check (0157) and the web app.
--
-- Re-runnable. Restated from 0155 (job_status_for_link, string_job_side) and
-- 0157 (report_day); only the count changes.
-- =============================================================================

create or replace function public.job_status_for_link(p_token text)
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
    || case when (select count(*) from locations where is_active) > 1
            then jsonb_build_object('store_name', (select name from locations where id = v_job.location_id))
            else '{}'::jsonb end;
end;
$function$;
revoke all on function job_status_for_link(text) from public, anon, authenticated;
grant execute on function job_status_for_link(text) to service_role;

create or replace function public.string_job_side(p_product_id uuid, p_job_id uuid, p_check_available boolean, p_side text, p_location_id uuid DEFAULT NULL::uuid)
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
        case when (select count(*) from locations where is_active) > 1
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

create or replace function public.report_day(p_day date, p_location_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_zone   text;
  v_from   timestamptz;
  v_to     timestamptz;
  v_result jsonb;
begin
  perform require_staff();
  -- Every store together is for admins; with one store it's the same as that store's own.
  if p_location_id is null and (select count(*) from locations where is_active) > 1 then
    perform require_admin();
  end if;
  if p_day is null then
    raise exception 'Choose a day' using errcode = '22023';
  end if;
  select time_zone into v_zone from settings where id;
  if v_zone is null then
    raise exception 'An admin needs to set the shop''s time zone in Settings first' using errcode = '22023';
  end if;
  if p_day > shop_day(now()) then
    raise exception 'That day hasn''t happened yet' using errcode = '22023';
  end if;
  v_from := p_day::timestamp at time zone v_zone;
  v_to := (p_day + 1)::timestamp at time zone v_zone;

  with a as (
    select * from daily_money_amounts(v_from, v_to, v_zone, p_location_id)
  ),
  is_item as (
    select a.*, (a.what = 'stringing' or a.what like 'sales:%') as item from a
  ),
  methods(method, label, ord) as (
    values ('cash', 'Cash', 1), ('credit', 'Card', 2), ('check', 'Check', 3),
           ('gift_card', 'Gift card', 4), ('store_credit', 'Store credit', 5)
  ),
  payments as (
    select m.method, m.label, m.ord,
           coalesce(sum(a.amt) filter (where a.source = 'sale'), 0) as taken,
           coalesce(-sum(a.amt) filter (where a.source = 'refund'), 0) as given_back
      from methods m left join a on a.what = m.method
     group by m.method, m.label, m.ord
  ),
  categories as (
    select case when what = 'stringing' then 'Stringing' else substr(what, 7) end as name,
           -coalesce(sum(amt) filter (where source = 'sale'), 0) as sold,
           coalesce(sum(amt) filter (where source = 'refund'), 0) as returned
      from is_item where item
     group by 1
  ),
  sessions as (
    select dr.name as drawer_name, l.name as store, ds.opened_at, ds.closed_at, ds.counted_cash,
           -- An open drawer's expected cash is worked out now; a closed one's as saved.
           coalesce(ds.expected_cash, x.expected_cash) as expected,
           x.float_amount, x.cash_sales, x.cash_refunds, x.paid_in, x.paid_out
      from drawer_sessions ds
      join drawers dr on dr.id = ds.drawer_id
      join locations l on l.id = dr.location_id
      cross join lateral drawer_cash_summary(ds.id) x
     where ds.business_day = p_day
       and (p_location_id is null or dr.location_id = p_location_id)
  ),
  exchange_rows as (
    select e.credit from exchanges e join sales s on s.id = e.sale_id
     where e.created_at >= v_from and e.created_at < v_to
       and (p_location_id is null or s.location_id = p_location_id)
  )
  select jsonb_build_object(
    'day', p_day,
    'time_zone', v_zone,
    'sales', jsonb_build_object(
      'count', (select count(*) from sales where sold_at >= v_from and sold_at < v_to
                  and (p_location_id is null or location_id = p_location_id)),
      'items', coalesce((select -sum(amt) from is_item where source = 'sale' and item), 0),
      'gift_cards', coalesce((select -sum(amt) from a where source = 'sale' and what = 'gift_card_sold'), 0),
      'tax', coalesce((select -sum(amt) from a where source = 'sale' and what = 'tax'), 0)),
    'refunds', jsonb_build_object(
      'count', (select count(*) from refunds where refunded_at >= v_from and refunded_at < v_to
                  and (p_location_id is null or location_id = p_location_id)),
      'items', coalesce((select sum(amt) from is_item where source = 'refund' and item), 0),
      'gift_cards', coalesce((select sum(amt) from a where source = 'refund' and what = 'gift_card_sold'), 0),
      'tax', coalesce((select sum(amt) from a where source = 'refund' and what = 'tax'), 0)),
    'exchanges', jsonb_build_object(
      'count', (select count(*) from exchange_rows),
      'credit', coalesce((select sum(credit) from exchange_rows), 0)),
    'payments', coalesce((
      select jsonb_agg(jsonb_build_object('method', method, 'label', label, 'taken', taken,
                                          'given_back', given_back, 'net', taken - given_back) order by ord)
        from payments where taken <> 0 or given_back <> 0), '[]'::jsonb),
    'categories', coalesce((
      select jsonb_agg(jsonb_build_object('name', name, 'sold', sold, 'returned', returned, 'net', sold - returned)
                       order by name)
        from categories), '[]'::jsonb),
    'drawers', coalesce((
      select jsonb_agg(jsonb_build_object(
               'drawer', drawer_name, 'opened_at', opened_at, 'closed_at', closed_at,
               'float', float_amount, 'cash_sales', cash_sales, 'cash_refunds', cash_refunds,
               'paid_in', paid_in, 'paid_out', paid_out, 'expected', expected,
               'counted', counted_cash, 'over_short', counted_cash - expected)
               -- Every store together: two can each have a "Front counter".
               || case when p_location_id is null and (select count(*) from locations where is_active) > 1
                       then jsonb_build_object('store', store) else '{}'::jsonb end
             order by case when p_location_id is null then store end, drawer_name, opened_at)
        from sessions), '[]'::jsonb)
  ) into v_result;

  -- Totals, rounded here so every screen and the saved Z copy agree (review 18).
  v_result := jsonb_set(v_result, '{sales,total}', to_jsonb(round(
    (v_result #>> '{sales,items}')::numeric + (v_result #>> '{sales,gift_cards}')::numeric
    + (v_result #>> '{sales,tax}')::numeric, 2)));
  v_result := jsonb_set(v_result, '{refunds,total}', to_jsonb(round(
    (v_result #>> '{refunds,items}')::numeric + (v_result #>> '{refunds,gift_cards}')::numeric
    + (v_result #>> '{refunds,tax}')::numeric, 2)));
  v_result := v_result || jsonb_build_object('net', jsonb_build_object(
    'items', (v_result #>> '{sales,items}')::numeric - (v_result #>> '{refunds,items}')::numeric,
    'tax', (v_result #>> '{sales,tax}')::numeric - (v_result #>> '{refunds,tax}')::numeric,
    'total', (v_result #>> '{sales,total}')::numeric - (v_result #>> '{refunds,total}')::numeric));
  return v_result;
end;
$function$;
revoke all on function report_day(date, uuid) from public, anon;
grant execute on function report_day(date, uuid) to authenticated;
