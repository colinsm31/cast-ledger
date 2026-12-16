-- =============================================================================
-- 0156_drawers_and_days_by_location.sql — each store's drawers and End of Day
-- (AceStock, Phase 6D)
--
--   1. Drawer names are unique within a store, and a register uses only its
--      own store's drawers (requested_drawer_id, register_drawer_session,
--      check_cash_drawer).
--   2. Each store closes its own days: close_day, reopen_day and
--      unclosed_days are about the register's store, is_day_closed about the
--      store given (or the register's), and the closed-day check about the
--      store each record belongs to. A refund of another store's sale counts
--      in the store that gives the money back.
--   3. report_day takes a store; left out, it's every store together. The
--      report saved with a close is that store's.
--
-- Closing still takes one lock for the whole shop, so a sale at another store
-- waits the moment a close takes. Re-runnable.
-- =============================================================================

-- 1. Drawers ------------------------------------------------------------------------
drop index if exists uq_drawers_name;
create unique index uq_drawers_name on drawers (location_id, lower(btrim(name)));
drop index if exists uq_day_closes_closed;
create unique index uq_day_closes_closed on day_closes (location_id, business_day) where reopened_at is null;

CREATE OR REPLACE FUNCTION public.requested_drawer_id()
 RETURNS uuid
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_value text;
  v_id    uuid;
begin
  v_value := nullif(current_setting('request.headers', true), '')::json ->> 'x-acestock-drawer';
  if v_value !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    return null;
  end if;
  select id into v_id from drawers where id = v_value::uuid and is_active and location_id = current_location_id();
  return v_id;
end;
$function$;
revoke all on function requested_drawer_id() from public, anon, authenticated;

CREATE OR REPLACE FUNCTION public.register_drawer_session()
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_drawer uuid := requested_drawer_id();
  v_ids    uuid[];
begin
  if v_drawer is null then
    select array_agg(id) into v_ids from (select id from drawers where is_active and location_id = current_location_id() limit 2) d;
    if cardinality(v_ids) = 1 then
      v_drawer := v_ids[1];
    end if;
  end if;
  if v_drawer is null then
    return null;
  end if;
  select array_agg(id) into v_ids
    from (select id from drawer_sessions where drawer_id = v_drawer and closed_at is null for key share) s;
  -- A drawer left open from an earlier day takes no new cash (review 10).
  if v_ids[1] is not null and (select time_zone from settings where id) is not null
     and (select business_day from drawer_sessions where id = v_ids[1]) < shop_day(now()) then
    return null;
  end if;
  return v_ids[1];
end;
$function$;
revoke all on function register_drawer_session() from public, anon, authenticated;

CREATE OR REPLACE FUNCTION public.check_cash_drawer()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_session uuid;
  v_action  text;
  v_drawer  drawers%rowtype;
  v_store   uuid;
begin
  if new.method <> 'cash'
     or not coalesce((select cash_needs_drawer and time_zone is not null from settings where id), false) then
    return new;
  end if;
  if tg_table_name = 'sale_payments' then
    select drawer_session_id into v_session from sales where id = new.sale_id;
    v_action := 'taking cash';
  else
    select drawer_session_id into v_session from refunds where id = new.refund_id;
    v_action := 'giving cash back';
  end if;
  if v_session is not null then
    return new;
  end if;

  v_store := current_location_id();
  -- The register's drawer: the one it names, else the only one in use (review 2).
  select * into v_drawer from drawers where id = requested_drawer_id();
  if not found and (select count(*) from drawers where is_active and location_id = v_store) = 1 then
    select * into v_drawer from drawers where is_active and location_id = v_store;
  end if;
  if v_drawer.id is not null then
    perform refuse_stale_drawer(v_drawer.id);
    raise exception 'Open % on the Cash drawer screen before %', v_drawer.name, v_action using errcode = '22023';
  end if;
  if exists (select 1 from drawers where is_active and location_id = v_store) then
    raise exception 'Choose this register''s drawer on the Cash drawer screen before %', v_action using errcode = '22023';
  end if;
  raise exception 'Add a cash drawer in Settings before %', v_action using errcode = '22023';
end;
$function$;
revoke all on function check_cash_drawer() from public, anon, authenticated;

-- 2. The day's report, for one store or all ---------------------------------------------
drop function if exists daily_money_amounts(timestamptz, timestamptz, text);
CREATE OR REPLACE FUNCTION public.daily_money_amounts(p_from timestamp with time zone, p_to timestamp with time zone, p_time_zone text, p_location_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(d date, source text, what text, amt numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with s as (
    select x.id, (x.sold_at at time zone p_time_zone)::date as d, x.tax
      from sales x where x.sold_at >= p_from and x.sold_at < p_to
       and (p_location_id is null or x.location_id = p_location_id)
  ),
  r as (
    select x.id, (x.refunded_at at time zone p_time_zone)::date as d, x.tax
      from refunds x where x.refunded_at >= p_from and x.refunded_at < p_to
       and (p_location_id is null or x.location_id = p_location_id)
  )
  -- Positive amounts are debits, negative credits.
  select s.d, 'sale', sp.method, sp.amount
    from sale_payments sp join s on s.id = sp.sale_id
   where sp.method <> 'exchange'
  union all
  select r.d, 'refund', rp.method, -rp.amount
    from refund_payments rp join r on r.id = rp.refund_id
   where rp.method <> 'exchange'
  union all
  select s.d, 'sale',
         case when sl.gift_card_id is not null then 'gift_card_sold'
              when sl.product_id is null then 'stringing'
              else 'sales:' || coalesce(c.name, '(no category)') end,
         -(sl.qty * sl.unit_price)
    from sale_lines sl join s on s.id = sl.sale_id
    left join products p on p.id = sl.product_id
    left join categories c on c.id = p.category_id
  union all
  select r.d, 'refund',
         case when sl.gift_card_id is not null then 'gift_card_sold'
              when sl.product_id is null then 'stringing'
              else 'sales:' || coalesce(c.name, '(no category)') end,
         rl.qty * rl.unit_price
    from refund_lines rl join r on r.id = rl.refund_id
    join sale_lines sl on sl.id = rl.sale_line_id
    left join products p on p.id = sl.product_id
    left join categories c on c.id = p.category_id
  union all
  select s.d, 'sale', 'tax', -s.tax from s
  union all
  select r.d, 'refund', 'tax', r.tax from r;
$function$;
revoke all on function daily_money_amounts(timestamptz, timestamptz, text, uuid) from public, anon;
grant execute on function daily_money_amounts(timestamptz, timestamptz, text, uuid) to authenticated;

drop function if exists report_day(date);
CREATE OR REPLACE FUNCTION public.report_day(p_day date, p_location_id uuid DEFAULT NULL::uuid)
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
               || case when p_location_id is null and (select count(*) from locations) > 1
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

-- 3. Closing a store's day ----------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.close_day(p_day date)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_open  text;
  v_zone  text;
  v_id    uuid;
  v_store uuid;
begin
  perform require_staff();
  v_store := current_location_id();
  if p_day is null then
    raise exception 'Choose a day' using errcode = '22023';
  end if;
  if p_day > shop_day(now()) then
    raise exception 'A day can''t be closed before it has started' using errcode = '22023';
  end if;
  perform pg_advisory_xact_lock(day_close_lock_key());

  if exists (select 1 from day_closes where business_day = p_day and location_id = v_store and reopened_at is null) then
    raise exception 'That day is already closed' using errcode = '22023';
  end if;
  select string_agg(dr.name, ', ' order by dr.name) into v_open
    from drawer_sessions ds join drawers dr on dr.id = ds.drawer_id
   where ds.closed_at is null and ds.business_day <= p_day and dr.location_id = v_store;
  if v_open is not null then
    raise exception 'Count and close every drawer first (still open: %)', v_open using errcode = '22023';
  end if;

  -- The moments the day ran from and to, kept with the close (review 9).
  select time_zone into v_zone from settings where id;
  insert into day_closes (business_day, location_id, report, closed_from, closed_to)
  values (p_day, v_store, report_day(p_day, v_store),
          p_day::timestamp at time zone v_zone, (p_day + 1)::timestamp at time zone v_zone)
  returning id into v_id;
  return v_id;
end;
$function$;

CREATE OR REPLACE FUNCTION public.reopen_day(p_day date, p_reason text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  perform require_staff();
  if auth.uid() is not null and not is_admin() then
    raise exception 'Only an admin can reopen a closed day' using errcode = '42501';
  end if;
  if char_length(btrim(p_reason)) > 500 then
    raise exception 'Keep the reason to 500 characters' using errcode = '22023';
  end if;
  perform pg_advisory_xact_lock(day_close_lock_key());

  update day_closes
     set reopened_at = now(),
         reopened_by = auth.uid(),
         reopen_reason = nullif(btrim(p_reason), '')
   where business_day = p_day and location_id = current_location_id() and reopened_at is null;
  if not found then
    raise exception 'That day isn''t closed' using errcode = '22023';
  end if;
end;
$function$;

drop function if exists is_day_closed(date);
CREATE OR REPLACE FUNCTION public.is_day_closed(p_day date, p_location_id uuid DEFAULT NULL::uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select exists (select 1 from day_closes where business_day = p_day
                   and location_id = coalesce(p_location_id, current_location_id()) and reopened_at is null);
$function$;
revoke all on function is_day_closed(date, uuid) from public, anon;
grant execute on function is_day_closed(date, uuid) to authenticated;

CREATE OR REPLACE FUNCTION public.unclosed_days(p_days integer DEFAULT 31)
 RETURNS SETOF date
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_zone  text;
  v_today date;
  v_from  date;
  v_first date;
  v_store uuid;
begin
  perform require_staff();
  select time_zone into v_zone from settings where id;
  if v_zone is null then
    return;
  end if;
  v_store := current_location_id();
  v_today := shop_day(now());
  v_from := v_today - greatest(least(coalesce(p_days, 31), 366), 1) + 1;
  -- Days before the store started using End of Day (its first drawer or close)
  -- were never going to be closed, so they aren't listed (0128).
  v_first := least((select min(ds.business_day) from drawer_sessions ds join drawers dr on dr.id = ds.drawer_id
                     where dr.location_id = v_store),
                   (select min(business_day) from day_closes where location_id = v_store));
  v_from := greatest(v_from, coalesce(v_first, v_today));
  return query
  select d from (
    select v_today as d
    union select (sold_at at time zone v_zone)::date from sales
     where location_id = v_store and sold_at >= v_from::timestamp at time zone v_zone
    union select (refunded_at at time zone v_zone)::date from refunds
     where location_id = v_store and refunded_at >= v_from::timestamp at time zone v_zone
    union select ds.business_day from drawer_sessions ds join drawers dr on dr.id = ds.drawer_id
     where dr.location_id = v_store and ds.business_day >= v_from
  ) days
   where d between v_from and v_today
     and not exists (select 1 from day_closes c where c.business_day = days.d and c.location_id = v_store and c.reopened_at is null)
   order by d;
end;
$function$;

-- A drawer session's store is its drawer's; a paid in or out's, its session's.
CREATE OR REPLACE FUNCTION public.guard_closed_day()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_value text := to_jsonb(new) ->> tg_argv[0];
  v_day   date;
  v_store uuid := (to_jsonb(new) ->> 'location_id')::uuid;
begin
  if v_value is null then
    return new;
  end if;
  if tg_table_name = 'drawer_sessions' then
    select location_id into v_store from drawers where id = new.drawer_id;
  elsif tg_table_name = 'drawer_movements' then
    select dr.location_id into v_store
      from drawer_sessions ds join drawers dr on dr.id = ds.drawer_id
     where ds.id = new.drawer_session_id;
  end if;
  perform pg_advisory_xact_lock_shared(day_close_lock_key());
  if v_value ~ '^\d{4}-\d{2}-\d{2}$' then
    select business_day into v_day from day_closes
     where reopened_at is null and location_id = v_store and business_day = v_value::date;
  else
    select business_day into v_day from day_closes
     where reopened_at is null and location_id = v_store and v_value::timestamptz >= closed_from and v_value::timestamptz < closed_to;
  end if;
  if v_day is not null then
    raise exception 'That business day (%) has been closed. An admin can reopen it on the End of Day screen',
      to_char(v_day, 'FMDy FMMon FMDD')
      using errcode = '22023';
  end if;
  return new;
end;
$function$;
revoke all on function guard_closed_day() from public, anon, authenticated;
