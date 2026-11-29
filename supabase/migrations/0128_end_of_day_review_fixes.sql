-- =============================================================================
-- 0128_end_of_day_review_fixes.sql — Phase 4B fixes from the 4C code review
-- (AceStock, Phase 4B)
--
-- Before:
--   • Stringing report: a return after a string change's give-back was split in
--     the charge's original proportion. A $48 job ($30 strings, $18 labour), $10
--     given back for a cheaper string, then returned for $38, came out strings
--     −$3.75 / labour +$3.75 instead of $0 / $0.
--   • End of Day listed up to 31 earlier days with sales as "not closed", even
--     days from before the shop started closing days.
--   • fill_sale_line_strings_split, 0117's one-time backfill, was left in place
--     (0103 dropped its own).
-- Now:
--   1. report_stringing_summary (as in 0117): a return splits by what's left on
--      the line after string-change give-backs.
--   2. unclosed_days (as in 0115): starts at the shop's first drawer session or
--      day close (today only if there's neither).
--   3. fill_sale_line_strings_split is dropped; it has run everywhere.
-- Re-runnable.
-- =============================================================================

-- 1. Stringing report ---------------------------------------------------------------
create or replace function report_stringing_summary(p_from timestamptz, p_to timestamptz)
returns table (
  jobs_entered    integer,
  rush_entered    integer,
  jobs_completed  integer,
  jobs_delivered  integer,
  jobs_cancelled  integer,
  jobs_waiting    integer,
  revenue         numeric,
  strings_revenue numeric,
  labor_revenue   numeric,
  refunds         numeric,
  net_revenue     numeric
)
language plpgsql
stable
set search_path = public, pg_temp
as $$
#variable_conflict use_column
begin
  perform require_admin();
  perform require_report_range(p_from, p_to);

  return query
  with charge_lines as (
    -- Each stringing line sold in any period, with the strings part saved on
    -- the line when it was rung (0117), and what string changes have given
    -- back on it (all strings, 0128).
    select sl.id, s.sold_at, sl.qty * sl.unit_price as amount, coalesce(sl.strings_amount, 0) as strings_part,
           coalesce((select sum(b.qty * b.unit_price) from refund_lines b
                      where b.sale_line_id = sl.id and b.kind = 'string_change'), 0) as changed_back
      from sale_lines sl
      join sales s on s.id = sl.sale_id
     where sl.string_job_id is not null
  ),
  charges as (
    select amount, strings_part from charge_lines
     where sold_at >= p_from and sold_at < p_to
  ),
  given_back as (
    -- A string change's give-back is all strings; other refunds split in the
    -- proportion of what's left on the line after those give-backs (0128: a
    -- $48 job of $30 strings + $18 labour, $10 given back, then returned for
    -- $38, is $20 strings + $18 labour back).
    select rl.qty * rl.unit_price as amount,
           case when rl.kind = 'string_change' then rl.qty * rl.unit_price
                when c.amount - c.changed_back <= 0 then 0
                else round(rl.qty * rl.unit_price * greatest(c.strings_part - c.changed_back, 0)
                           / (c.amount - c.changed_back), 2) end as strings_part
      from refund_lines rl
      join refunds r on r.id = rl.refund_id
      join charge_lines c on c.id = rl.sale_line_id
     where r.refunded_at >= p_from and r.refunded_at < p_to
  ),
  totals as (
    select coalesce((select sum(amount) from charges), 0)                                        as rev,
           coalesce((select sum(strings_part) from charges), 0)
             - coalesce((select sum(strings_part) from given_back), 0)                           as strings_rev,
           coalesce((select sum(amount) from given_back), 0)                                     as back
  )
  select
    (select count(*) from string_jobs j where j.entered_at >= p_from and j.entered_at < p_to)::int,
    (select count(*) from string_jobs j where j.entered_at >= p_from and j.entered_at < p_to and j.is_rush)::int,
    (select count(*) from string_jobs j where j.completed_at >= p_from and j.completed_at < p_to)::int,
    (select count(*) from string_jobs j where j.delivered_at >= p_from and j.delivered_at < p_to)::int,
    (select count(*) from string_jobs j where j.cancelled_at >= p_from and j.cancelled_at < p_to)::int,
    (select count(*) from string_jobs j where j.status = 'entered')::int,
    t.rev,
    t.strings_rev,
    t.rev - t.back - t.strings_rev,
    t.back,
    t.rev - t.back
  from totals t;
end;
$$;
revoke all on function report_stringing_summary(timestamptz, timestamptz) from public, anon;
grant execute on function report_stringing_summary(timestamptz, timestamptz) to authenticated;

-- 2. Days still open ------------------------------------------------------------------
create or replace function unclosed_days(p_days integer default 31)
returns setof date
language plpgsql
stable
set search_path = public, pg_temp
as $$
declare
  v_zone  text;
  v_today date;
  v_from  date;
  v_first date;
begin
  perform require_staff();
  select time_zone into v_zone from settings where id;
  if v_zone is null then
    return;
  end if;
  v_today := shop_day(now());
  v_from := v_today - greatest(least(coalesce(p_days, 31), 366), 1) + 1;
  -- Days before the shop started using End of Day (its first drawer or close)
  -- were never going to be closed, so they aren't listed (0128).
  v_first := least((select min(business_day) from drawer_sessions), (select min(business_day) from day_closes));
  v_from := greatest(v_from, coalesce(v_first, v_today));
  return query
  select d from (
    select v_today as d
    union select (sold_at at time zone v_zone)::date from sales
     where sold_at >= v_from::timestamp at time zone v_zone
    union select (refunded_at at time zone v_zone)::date from refunds
     where refunded_at >= v_from::timestamp at time zone v_zone
    union select business_day from drawer_sessions where business_day >= v_from
  ) days
   where d between v_from and v_today
     and not exists (select 1 from day_closes c where c.business_day = days.d and c.reopened_at is null)
   order by d;
end;
$$;
revoke all on function unclosed_days(integer) from public, anon;
grant execute on function unclosed_days(integer) to authenticated;

-- 3. The one-time backfill ------------------------------------------------------------
drop function if exists fill_sale_line_strings_split();
