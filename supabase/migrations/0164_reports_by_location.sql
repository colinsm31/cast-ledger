-- =============================================================================
-- 0164_reports_by_location.sql — reports for one store or all (AceStock, Phase 6D)
--
--   Each report takes p_location_id: a store's figures, or left out (null)
--   every store together. The screen offers "all stores together" to admins
--   only; reports were already admin-only (decision A: other stores' figures
--   stay readable).
--     - report_sales_by: sales at the store (refunds at the store they were
--       given at), and a new grouping by store.
--     - report_price_changes: changes made at the store.
--     - report_stringing / report_stringing_summary: jobs at the store;
--       stringing money taken and given back at the store.
--     - report_demos: loans made from the store; out now from it.
--     - report_inventory_value: stock and demo frames at the store, plus
--       stock on its way in a transfer (to the store, or anywhere for all).
--     - report_daily_summary (QuickBooks): the store's money.
--   Balances and catalog price history stay shop-wide. Old signatures are
--   dropped. Re-runnable.
-- =============================================================================

-- report_sales_by (restated from 0129) ----------------------------------------------------
drop function if exists report_sales_by(timestamptz, timestamptz, text);
CREATE OR REPLACE FUNCTION public.report_sales_by(p_from timestamp with time zone, p_to timestamp with time zone, p_group text, p_location_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(group_key text, label text, detail text, tickets integer, qty_sold integer, sales numeric, discounts numeric, qty_returned integer, returns numeric, net_qty integer, net_sales numeric, costed_sales numeric, cost numeric, margin numeric, margin_pct numeric, uncosted_qty integer, cost_estimated boolean)
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
#variable_conflict use_column
begin
  perform require_admin();
  perform require_report_range(p_from, p_to);
  if p_group is null or p_group not in ('category', 'brand', 'product', 'staff', 'store') then
    raise exception 'A sales report is by category, brand, product, staff or store, not %', coalesce(p_group, '(nothing)')
      using errcode = '22023';
  end if;

  return query
  with moves as (
    -- Sold in the period. Only a line's first charge counts as items sold; a
    -- later string change adds money, not another job.
    select s.id as sale_id, s.user_id, s.location_id as store_id, sl.product_id,
           case when sl.kind = 'charge' then sl.qty else 0 end as qty,
           sl.qty * sl.unit_price as amount,
           sl.qty * (coalesce(sl.price_before_discount, sl.unit_price) - sl.unit_price) as discount,
           sl.qty as cost_qty, sl.unit_cost, sl.unit_cost_estimated,
           false as is_return
      from sale_lines sl
      join sales s on s.id = sl.sale_id
     where s.sold_at >= p_from and s.sold_at < p_to
       and sl.gift_card_id is null
       and (p_location_id is null or s.location_id = p_location_id)
    union all
    -- Refunded in the period, against the line's original sale; at the store
    -- it was given at (0164).
    select s.id, s.user_id, r.location_id, sl.product_id,
           case when rl.kind = 'return' and sl.kind = 'charge' then rl.qty else 0 end,
           rl.qty * rl.unit_price,
           0::numeric,
           -rl.qty, sl.unit_cost, sl.unit_cost_estimated,
           true
      from refund_lines rl
      join refunds r on r.id = rl.refund_id
      join sale_lines sl on sl.id = rl.sale_line_id
      join sales s on s.id = sl.sale_id
     where r.refunded_at >= p_from and r.refunded_at < p_to
       and sl.gift_card_id is null
       and (p_location_id is null or r.location_id = p_location_id)
  ),
  keyed as (
    select m.*,
           case
             when p_group = 'staff'   then coalesce(m.user_id::text, '')
             when p_group = 'store'   then m.store_id::text
             when m.product_id is null then 'stringing'
             when p_group = 'category' then p.category_id::text
             when p_group = 'brand'    then coalesce(nullif(trim(p.brand), ''), '')
             else p.id::text
           end as k,
           case
             when p_group = 'staff'   then coalesce(pr.email, '(not recorded)')
             when p_group = 'store'   then loc.name
             when m.product_id is null then 'Stringing'
             when p_group = 'category' then c.name
             when p_group = 'brand'    then coalesce(nullif(trim(p.brand), ''), '(no brand)')
             else trim(coalesce(p.brand, '') || ' ' || p.name)
           end as lbl,
           case
             when p_group = 'product' and m.product_id is not null then c.name
           end as dtl
      from moves m
      left join products p   on p.id = m.product_id
      left join categories c on c.id = p.category_id
      left join profiles pr  on pr.id = m.user_id
      left join locations loc on loc.id = m.store_id
  ),
  grouped as (
    select k, min(lbl) as lbl, min(dtl) as dtl,
           count(distinct sale_id) filter (where not is_return)::int                 as tickets,
           coalesce(sum(qty) filter (where not is_return), 0)::int                   as qty_sold,
           coalesce(sum(amount) filter (where not is_return), 0)                     as sales,
           coalesce(sum(discount), 0)                                                as discounts,
           coalesce(sum(qty) filter (where is_return), 0)::int                       as qty_returned,
           coalesce(sum(amount) filter (where is_return), 0)                         as returns,
           coalesce(sum(case when is_return then -amount else amount end)
                    filter (where unit_cost is not null), 0)                         as costed_sales,
           coalesce(sum(cost_qty * unit_cost), 0)                                    as cost,
           count(*) filter (where unit_cost is not null) > 0                         as has_cost,
           coalesce(sum(cost_qty) filter (where product_id is not null and unit_cost is null), 0)::int
                                                                                     as uncosted_qty,
           coalesce(bool_or(unit_cost_estimated), false)                             as cost_estimated
      from keyed
     group by k
  )
  select g.k, g.lbl, g.dtl, g.tickets, g.qty_sold, g.sales, g.discounts, g.qty_returned, g.returns,
         g.qty_sold - g.qty_returned,
         g.sales - g.returns,
         g.costed_sales,
         g.cost,
         case when g.has_cost then g.costed_sales - g.cost end,
         case when g.has_cost and g.costed_sales <> 0
              then round(100 * (g.costed_sales - g.cost) / g.costed_sales, 1) end,
         g.uncosted_qty,
         g.cost_estimated
    from grouped g
   order by g.sales - g.returns desc, g.lbl, g.k;
end;
$function$;
revoke all on function report_sales_by(timestamptz, timestamptz, text, uuid) from public, anon;
grant execute on function report_sales_by(timestamptz, timestamptz, text, uuid) to authenticated;

-- report_price_changes -------------------------------------------------------------------
drop function if exists report_price_changes(timestamptz, timestamptz);
CREATE OR REPLACE FUNCTION public.report_price_changes(p_from timestamp with time zone, p_to timestamp with time zone, p_location_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(kind text, sold_at timestamp with time zone, sale_id uuid, made_by text, approved_by text, item text, qty integer, from_price numeric, to_price numeric, amount numeric, reason text)
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
#variable_conflict use_column
begin
  perform require_admin();
  perform require_report_range(p_from, p_to);

  return query
  with lines as (
    select s.id as sid, s.sold_at as at, s.ticket_discount_reason,
           coalesce(maker.email, '(not recorded)') as maker,
           approver.email as approver,
           sl.id as line_id, sl.qty as n, sl.unit_price, sl.list_price, sl.price_reason, sl.discount_reason,
           coalesce(sl.price_before_discount, sl.unit_price) as before_discount,
           coalesce(sl.line_discount_each, 0) as line_each,
           coalesce(sl.ticket_discount_each, 0) as ticket_each,
           case
             when sl.product_id is not null then trim(coalesce(p.brand, '') || ' ' || p.name)
             when sl.string_job_id is not null then 'Stringing'
             else 'Gift card'
           end as item_name
      from sales s
      join sale_lines sl on sl.sale_id = s.id
      left join products p on p.id = sl.product_id
      left join profiles maker on maker.id = s.user_id
      left join profiles approver on approver.id = s.discount_approved_by
     where s.sold_at >= p_from and s.sold_at < p_to
       and (p_location_id is null or s.location_id = p_location_id)
  ),
  changes as (
    select 'price_change'::text as k, 1 as ord, l.*, l.list_price as was, l.before_discount as now_price,
           l.price_reason as why, null::text as ok_by
      from lines l
     where l.list_price is not null and l.before_discount <> l.list_price
    union all
    select 'line_discount', 2, l.*, l.before_discount, l.before_discount - l.line_each,
           l.discount_reason, l.approver
      from lines l
     where l.line_each > 0
    union all
    select 'ticket_discount', 3, l.*, l.before_discount - l.line_each, l.unit_price,
           l.ticket_discount_reason, l.approver
      from lines l
     where l.ticket_each > 0
  )
  select x.k, x.at, x.sid, x.maker, x.ok_by, x.item_name, x.n, x.was, x.now_price, x.taken, x.why
    from (
      select c.k, c.at, c.sid, c.maker, c.ok_by, c.item_name, c.n, c.was, c.now_price,
             c.n * (c.was - c.now_price) as taken,
             coalesce(nullif(trim(c.why), ''), '(none)') as why,
             c.line_id, c.ord
        from changes c
      union all
      -- A refund paid back a different way than the sale was paid (0104): no
      -- amount taken off, but who did it and when are on record.
      select 'payment_type_change', r.refunded_at, r.sale_id,
             coalesce(refunder.email, '(not recorded)'), null::text,
             'Refund paid by ' || array_to_string(array(
               select case m when 'credit' then 'card' when 'store_credit' then 'store credit'
                             when 'gift_card' then 'gift card' else m end
                 from unnest(r.method_changed_to) m), ', '),
             null::integer, null::numeric, null::numeric, null::numeric,
             coalesce(nullif(trim(r.method_change_reason), ''), '(none)'),
             null::uuid, 4
        from refunds r
        left join profiles refunder on refunder.id = r.user_id
       where r.method_changed_to is not null
         and r.refunded_at >= p_from and r.refunded_at < p_to
         and (p_location_id is null or r.location_id = p_location_id)
    ) x
   order by x.at, x.sid, x.item_name, x.line_id nulls last, x.ord;
end;
$function$;
revoke all on function report_price_changes(timestamptz, timestamptz, uuid) from public, anon;
grant execute on function report_price_changes(timestamptz, timestamptz, uuid) to authenticated;

-- report_stringing ----------------------------------------------------------------------
drop function if exists report_stringing(timestamptz, timestamptz);
CREATE OR REPLACE FUNCTION public.report_stringing(p_from timestamp with time zone, p_to timestamp with time zone, p_location_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(stringer text, jobs_completed integer, rush integer, customer_supplied integer, on_time integer, late integer, avg_hours numeric)
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
#variable_conflict use_column
begin
  perform require_admin();
  perform require_report_range(p_from, p_to);

  return query
  select coalesce(nullif(trim(j.strung_by), ''), '(not recorded)') as who,
         count(*)::int,
         count(*) filter (where j.is_rush)::int,
         count(*) filter (where j.main_customer_supplied or j.cross_customer_supplied)::int,
         count(*) filter (where j.promised_at is not null and j.completed_at <= j.promised_at)::int,
         count(*) filter (where j.promised_at is not null and j.completed_at > j.promised_at)::int,
         round((avg(extract(epoch from (j.completed_at - j.entered_at))) / 3600)::numeric, 1)
    from string_jobs j
   where j.completed_at >= p_from and j.completed_at < p_to
     and (p_location_id is null or j.location_id = p_location_id)
   group by 1
   order by 2 desc, 1;
end;
$function$;
revoke all on function report_stringing(timestamptz, timestamptz, uuid) from public, anon;
grant execute on function report_stringing(timestamptz, timestamptz, uuid) to authenticated;

-- report_stringing_summary (restated from 0134) ------------------------------------------
drop function if exists report_stringing_summary(timestamptz, timestamptz);
CREATE OR REPLACE FUNCTION public.report_stringing_summary(p_from timestamp with time zone, p_to timestamp with time zone, p_location_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(jobs_entered integer, rush_entered integer, jobs_completed integer, jobs_delivered integer, jobs_cancelled integer, jobs_waiting integer, revenue numeric, strings_revenue numeric, labor_revenue numeric, refunds numeric, net_revenue numeric)
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
#variable_conflict use_column
begin
  perform require_admin();
  perform require_report_range(p_from, p_to);

  return query
  with charge_lines as (
    -- Each stringing line sold in any period, with the strings part saved on
    -- the line when it was rung (0117).
    select sl.id, s.sold_at, s.location_id, sl.qty * sl.unit_price as amount, coalesce(sl.strings_amount, 0) as strings_part
      from sale_lines sl
      join sales s on s.id = sl.sale_id
     where sl.string_job_id is not null
  ),
  charges as (
    select amount, strings_part from charge_lines
     where sold_at >= p_from and sold_at < p_to
       and (p_location_id is null or location_id = p_location_id)
  ),
  given_back as (
    -- Each refund of a stringing line, walked in order per line (0134): a
    -- string change's give-back is strings, up to the strings still on the
    -- line; any other refund splits in the proportion of what's still on it.
    -- So a $48 job of $30 strings + $18 labour, $10 given back and then
    -- returned for $38, is $20 strings + $18 labour back (0128); returned for
    -- $38 first, a later $10 give-back is the $6.25 of strings left plus
    -- $3.75 labour, never more strings than the line had.
    with recursive in_period as (
      select distinct rl.sale_line_id
        from refund_lines rl join refunds r on r.id = rl.refund_id
       where r.refunded_at >= p_from and r.refunded_at < p_to
    ),
    ordered as (
      select rl.id, rl.sale_line_id, rl.kind, rl.qty * rl.unit_price as amount, r.refunded_at, r.location_id,
             row_number() over (partition by rl.sale_line_id order by r.refunded_at, r.id, rl.id) as step
        from refund_lines rl
        join refunds r on r.id = rl.refund_id
       where rl.sale_line_id in (select sale_line_id from in_period)
    ),
    walk as (
      select o.sale_line_id, o.step, o.refunded_at, o.location_id, o.amount, s.strings_part,
             c.strings_part - s.strings_part as strings_left, c.amount - o.amount as amount_left
        from ordered o
        join charge_lines c on c.id = o.sale_line_id
        cross join lateral (select case
                                     when o.kind = 'string_change' then least(o.amount, greatest(c.strings_part, 0))
                                     when c.amount <= 0 then 0
                                     else round(o.amount * greatest(c.strings_part, 0) / c.amount, 2)
                                   end as strings_part) s
       where o.step = 1
      union all
      select o.sale_line_id, o.step, o.refunded_at, o.location_id, o.amount, s.strings_part,
             w.strings_left - s.strings_part, w.amount_left - o.amount
        from walk w
        join ordered o on o.sale_line_id = w.sale_line_id and o.step = w.step + 1
        cross join lateral (select case
                                     when o.kind = 'string_change' then least(o.amount, greatest(w.strings_left, 0))
                                     when w.amount_left <= 0 then 0
                                     else round(o.amount * greatest(w.strings_left, 0) / w.amount_left, 2)
                                   end as strings_part) s
    )
    -- Every refund of the line is walked (the split depends on them all);
    -- only those given at the store count (0164).
    select amount, strings_part from walk
     where refunded_at >= p_from and refunded_at < p_to
       and (p_location_id is null or location_id = p_location_id)
  ),
  totals as (
    select coalesce((select sum(amount) from charges), 0)                                        as rev,
           coalesce((select sum(strings_part) from charges), 0)
             - coalesce((select sum(strings_part) from given_back), 0)                           as strings_rev,
           coalesce((select sum(amount) from given_back), 0)                                     as back
  )
  select
    (select count(*) from string_jobs j where j.entered_at >= p_from and j.entered_at < p_to and (p_location_id is null or j.location_id = p_location_id))::int,
    (select count(*) from string_jobs j where j.entered_at >= p_from and j.entered_at < p_to and (p_location_id is null or j.location_id = p_location_id) and j.is_rush)::int,
    (select count(*) from string_jobs j where j.completed_at >= p_from and j.completed_at < p_to and (p_location_id is null or j.location_id = p_location_id))::int,
    (select count(*) from string_jobs j where j.delivered_at >= p_from and j.delivered_at < p_to and (p_location_id is null or j.location_id = p_location_id))::int,
    (select count(*) from string_jobs j where j.cancelled_at >= p_from and j.cancelled_at < p_to and (p_location_id is null or j.location_id = p_location_id))::int,
    (select count(*) from string_jobs j where j.status = 'entered'
                                                and (p_location_id is null or j.location_id = p_location_id))::int,
    t.rev,
    t.strings_rev,
    t.rev - t.back - t.strings_rev,
    t.back,
    t.rev - t.back
  from totals t;
end;
$function$;
revoke all on function report_stringing_summary(timestamptz, timestamptz, uuid) from public, anon;
grant execute on function report_stringing_summary(timestamptz, timestamptz, uuid) to authenticated;

-- report_demos ---------------------------------------------------------------------------
drop function if exists report_demos(timestamptz, timestamptz);
CREATE OR REPLACE FUNCTION public.report_demos(p_from timestamp with time zone, p_to timestamp with time zone, p_location_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(product_id uuid, racquet text, loans integer, led_to_sale integer, conversion_pct numeric, returned integer, retired integer, avg_days_out numeric, out_now integer, overdue_now integer)
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
#variable_conflict use_column
begin
  perform require_admin();
  perform require_report_range(p_from, p_to);

  return query
  with loans as (
    select u.product_id as pid, l.*
      from demo_loans l
      join product_units u on u.id = l.product_unit_id
     where p_location_id is null or l.location_id = p_location_id
  ),
  by_model as (
    select pid,
           count(*) filter (where out_at >= p_from and out_at < p_to)::int                         as lent,
           count(*) filter (where out_at >= p_from and out_at < p_to and sale_id is not null)::int as sold,
           count(*) filter (where back_at >= p_from and back_at < p_to)::int                       as back,
           count(*) filter (where back_at >= p_from and back_at < p_to and back_status = 'retired')::int
                                                                                                   as gone,
           avg(extract(epoch from (back_at - out_at)) / 86400)
             filter (where back_at >= p_from and back_at < p_to)                                   as days,
           count(*) filter (where back_at is null)::int                                            as open,
           count(*) filter (where back_at is null and due_back_at < now())::int                    as late
      from loans
     group by pid
  )
  select b.pid,
         trim(coalesce(p.brand, '') || ' ' || p.name),
         b.lent,
         b.sold,
         case when b.lent > 0 then round(100.0 * b.sold / b.lent, 1) end,
         b.back,
         b.gone,
         round(b.days::numeric, 1),
         b.open,
         b.late
    from by_model b
    join products p on p.id = b.pid
   where b.lent + b.back + b.open > 0
   order by b.lent desc, b.open desc, 2, 1;
end;
$function$;
revoke all on function report_demos(timestamptz, timestamptz, uuid) from public, anon;
grant execute on function report_demos(timestamptz, timestamptz, uuid) to authenticated;

-- report_inventory_value: a store's stock, plus stock on its way --------------------------
drop function if exists report_inventory_value();
CREATE OR REPLACE FUNCTION public.report_inventory_value(p_location_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(product_id uuid, product text, category text, brand text, is_serialized boolean, on_hand numeric, cost numeric, sell_price numeric, value_at_cost numeric, retail_value numeric, demo_frames integer, demo_value_at_cost numeric, on_the_way numeric, on_the_way_value_at_cost numeric)
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
#variable_conflict use_column
begin
  perform require_admin();

  return query
  with stock as (
    -- The store's stock, or every store's together.
    select ps.product_id as pid, ps.on_hand as qty
      from product_stock ps
     where p_location_id is null
    union all
    select ls.product_id, ls.on_hand
      from location_stock ls
     where ls.location_id = p_location_id
  ),
  demo as (
    select u.product_id as pid, count(*)::int as frames
      from product_units u
     where u.status in ('demo', 'assigned')
       and (p_location_id is null or u.location_id = p_location_id)
     group by u.product_id
  ),
  moving as (
    -- Sent and not yet received: out of the sending store's stock, not yet
    -- in the receiving store's (0159). Counted at the store it's going to.
    select w.product_id as pid, sum(w.qty) as qty
      from stock_on_the_way w
     where p_location_id is null or w.location_id = p_location_id
     group by w.product_id
  )
  select p.id,
         trim(coalesce(p.brand, '') || ' ' || p.name),
         c.name,
         nullif(trim(p.brand), ''),
         p.is_serialized,
         coalesce(st.qty, 0),
         p.cost,
         p.sell_price,
         greatest(coalesce(st.qty, 0), 0) * p.cost,
         greatest(coalesce(st.qty, 0), 0) * p.sell_price,
         coalesce(d.frames, 0),
         case when d.frames is not null then d.frames * p.cost end,
         coalesce(m.qty, 0),
         case when m.qty is not null then m.qty * p.cost end
    from products p
    left join stock st on st.pid = p.id
    left join categories c on c.id = p.category_id
    left join demo d on d.pid = p.id
    left join moving m on m.pid = p.id
   where coalesce(st.qty, 0) <> 0 or d.frames is not null or m.qty is not null
   order by c.sort_order nulls last, c.name, nullif(trim(p.brand), '') nulls last, p.name, p.id;
end;
$function$;
revoke all on function report_inventory_value(uuid) from public, anon;
grant execute on function report_inventory_value(uuid) to authenticated;

-- report_daily_summary (QuickBooks) -------------------------------------------------------
drop function if exists report_daily_summary(timestamptz, timestamptz, text);
CREATE OR REPLACE FUNCTION public.report_daily_summary(p_from timestamp with time zone, p_to timestamp with time zone, p_time_zone text, p_location_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(day date, line_no integer, account text, debit numeric, credit numeric, memo text)
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
#variable_conflict use_column
declare
  v settings%rowtype;
begin
  perform require_admin();
  perform require_report_range(p_from, p_to);
  if p_time_zone is null or not exists (select 1 from pg_timezone_names where name = p_time_zone) then
    raise exception 'Unknown time zone: %', coalesce(p_time_zone, '(none)')
      using errcode = '22023';
  end if;
  select * into v from settings where id;

  return query
  with amounts as (
    select a.d, a.what, a.amt from daily_money_amounts(p_from, p_to, p_time_zone, p_location_id) a
  ),
  named as (
    select a.d,
           case a.what
             when 'cash'           then v.qb_cash_account
             when 'credit'         then v.qb_card_account
             when 'check'          then v.qb_check_account
             when 'gift_card'      then v.qb_gift_card_account
             when 'gift_card_sold' then v.qb_gift_card_account
             when 'store_credit'   then v.qb_store_credit_account
             when 'tax'            then v.qb_sales_tax_account
             when 'stringing'      then v.qb_stringing_account
             else v.qb_sales_account
           end as acct,
           case a.what
             when 'cash'           then 'Cash'
             when 'credit'         then 'Card'
             when 'check'          then 'Checks'
             when 'gift_card'      then 'Paid by gift card'
             when 'gift_card_sold' then 'Gift cards sold'
             when 'store_credit'   then 'Paid by store credit'
             when 'tax'            then 'Sales tax'
             when 'stringing'      then 'Stringing'
             else 'Sales: ' || substr(a.what, 7)
           end as note,
           case a.what
             when 'cash' then 1 when 'credit' then 2 when 'check' then 3
             when 'gift_card' then 4 when 'store_credit' then 5
             when 'stringing' then 7 when 'gift_card_sold' then 8 when 'tax' then 9
             else 6
           end as ord,
           a.amt
      from amounts a
  ),
  summed as (
    select n.d, n.acct, n.note, min(n.ord) as ord, sum(n.amt) as total
      from named n
     group by n.d, n.acct, n.note
    having sum(n.amt) <> 0
  )
  select x.d,
         (row_number() over (partition by x.d order by x.ord, x.note))::int,
         x.acct,
         case when x.total > 0 then x.total end,
         case when x.total < 0 then -x.total end,
         x.note
    from summed x
   order by x.d, 2;
end;
$function$;
revoke all on function report_daily_summary(timestamptz, timestamptz, text, uuid) from public, anon;
grant execute on function report_daily_summary(timestamptz, timestamptz, text, uuid) to authenticated;
