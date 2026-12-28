-- =============================================================================
-- 0166_location_review_fixes.sql — code review of several stores, part B
-- (AceStock, Phase 6D)
--
--   1. report_inventory_value: every store together is worth what the stores
--      are worth added up. A store below zero no longer takes value off
--      another store's stock.
--   2. A store can't close with a business day still to close: once it's
--      closed no register is there to close the day. A store that never used
--      End of Day has none. open_days_at() works the days out for this and
--      for unclosed_days(). Closing also waits for sales and refunds under way.
--   3. A retired frame can't go back into stock or the demo rack at a closed
--      store.
-- Re-runnable.
-- =============================================================================

-- 1. Inventory value -------------------------------------------------------------------------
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
    -- The store's stock, or every store's together. Each store's stock below
    -- zero is worth nothing there, so it takes nothing off another's (0166).
    select ls.product_id as pid, sum(ls.on_hand) as qty, sum(greatest(ls.on_hand, 0)) as worth
      from location_stock ls
     where p_location_id is null or ls.location_id = p_location_id
     group by ls.product_id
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
         coalesce(st.worth, 0) * p.cost,
         coalesce(st.worth, 0) * p.sell_price,
         coalesce(d.frames, 0),
         case when d.frames is not null then d.frames * p.cost end,
         coalesce(m.qty, 0),
         case when m.qty is not null then m.qty * p.cost end
    from products p
    left join stock st on st.pid = p.id
    left join categories c on c.id = p.category_id
    left join demo d on d.pid = p.id
    left join moving m on m.pid = p.id
   where coalesce(st.qty, 0) <> 0 or coalesce(st.worth, 0) <> 0 or d.frames is not null or m.qty is not null
   order by c.sort_order nulls last, c.name, nullif(trim(p.brand), '') nulls last, p.name, p.id;
end;
$function$;
revoke all on function report_inventory_value(uuid) from public, anon;
grant execute on function report_inventory_value(uuid) to authenticated;

-- 2. Days still to close ---------------------------------------------------------------------
-- A store's days with sales, refunds or an open or closed drawer and no close
-- in force, from the first day it used End of Day (its first drawer or close,
-- 0128). None for a store that never has.
create or replace function open_days_at(p_location_id uuid, p_days integer default 31)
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
  v_first := least((select min(ds.business_day) from drawer_sessions ds join drawers dr on dr.id = ds.drawer_id
                     where dr.location_id = p_location_id),
                   (select min(business_day) from day_closes where location_id = p_location_id));
  if v_first is null then
    return;
  end if;
  v_today := shop_day(now());
  v_from := greatest(v_today - greatest(least(coalesce(p_days, 31), 366), 1) + 1, v_first);
  return query
  select d from (
    select (sold_at at time zone v_zone)::date as d from sales
     where location_id = p_location_id and sold_at >= v_from::timestamp at time zone v_zone
    union select (refunded_at at time zone v_zone)::date from refunds
     where location_id = p_location_id and refunded_at >= v_from::timestamp at time zone v_zone
    union select ds.business_day from drawer_sessions ds join drawers dr on dr.id = ds.drawer_id
     where dr.location_id = p_location_id and ds.business_day >= v_from
  ) days
   where d between v_from and v_today
     and not exists (select 1 from day_closes c
                      where c.business_day = days.d and c.location_id = p_location_id and c.reopened_at is null)
   order by d;
end;
$$;
revoke all on function open_days_at(uuid, integer) from public, anon;
grant execute on function open_days_at(uuid, integer) to authenticated;
comment on function open_days_at(uuid, integer) is
  'A store''s days with activity and no close, since it began using End of Day (0166)';

-- This register's store: those days, plus today until it's closed.
create or replace function unclosed_days(p_days integer default 31)
returns setof date
language plpgsql
stable
set search_path = public, pg_temp
as $$
declare
  v_store uuid;
  v_today date;
begin
  perform require_staff();
  if (select time_zone from settings where id) is null then
    return;
  end if;
  v_store := current_location_id();
  v_today := shop_day(now());
  return query
  select d from (
    select o as d from open_days_at(v_store, p_days) o
    union
    select v_today
     where not exists (select 1 from day_closes c
                        where c.business_day = v_today and c.location_id = v_store and c.reopened_at is null)
  ) days
   order by d;
end;
$$;
revoke all on function unclosed_days(integer) from public, anon;
grant execute on function unclosed_days(integer) to authenticated;

create or replace function location_close_blockers(p_location_id uuid)
returns text[]
language sql
stable
set search_path = public, pg_temp
as $$
  select array_remove(array[
    (select count_phrase(count(*), 'product in stock', 'products in stock')
       from location_stock ls join products p on p.id = ls.product_id
      where ls.location_id = p_location_id and not p.is_serialized and ls.on_hand <> 0 having count(*) > 0),
    (select count_phrase(count(*), 'frame', 'frames') from product_units
      where location_id = p_location_id and status in ('in_stock', 'demo', 'assigned') having count(*) > 0),
    (select count_phrase(count(*), 'demo out', 'demos out') from demo_loans
      where location_id = p_location_id and back_at is null having count(*) > 0),
    (select count_phrase(count(*), 'open drawer', 'open drawers')
       from drawer_sessions s join drawers d on d.id = s.drawer_id
      where d.location_id = p_location_id and s.closed_at is null having count(*) > 0),
    (select 'an open stock count' from stock_counts
      where location_id = p_location_id and status = 'open' limit 1),
    (select count_phrase(count(*), 'transfer', 'transfers') from stock_transfers
      where p_location_id in (from_location_id, to_location_id) and status in ('draft', 'sent') having count(*) > 0),
    (select count_phrase(count(*), 'string job', 'string jobs') from string_jobs
      where location_id = p_location_id and status in ('entered', 'complete') having count(*) > 0),
    (select count_phrase(count(*), 'open purchase order', 'open purchase orders') from purchase_orders
      where location_id = p_location_id and status in ('draft', 'sent') having count(*) > 0),
    (select count_phrase(count(*), 'held ticket', 'held tickets') from held_tickets
      where location_id = p_location_id and expires_at > now() having count(*) > 0),
    (select count_phrase(count(*), 'day to close in End of Day', 'days to close in End of Day')
       from open_days_at(p_location_id) having count(*) > 0)
  ], null);
$$;
revoke all on function location_close_blockers(uuid) from public, anon, authenticated;

create or replace function set_location_active(p_location_id uuid, p_active boolean)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_store    locations%rowtype;
  v_blockers text[];
begin
  perform require_admin();
  if p_active is null then
    raise exception 'Say whether the store opens or closes' using errcode = '22023';
  end if;
  select * into v_store from locations where id = p_location_id for update;
  if not found then
    raise exception 'Unknown store %', p_location_id using errcode = '22023';
  end if;
  if v_store.is_active = p_active then
    return;
  end if;

  if not p_active then
    if not exists (select 1 from locations where is_active and id <> p_location_id) then
      raise exception '% is the only store in use, so it can''t close', v_store.name using errcode = '22023';
    end if;
    -- Wait for anything adding to a store to finish, and hold off new ones
    -- until this commits; they then find the store closed.
    -- Refunds and sales come first, as an exchange writes them.
    lock table refunds, sales, inventory_txns, product_units, demo_loans, drawer_sessions, stock_counts, stock_transfers,
               string_jobs, purchase_orders, held_tickets in share mode;
    v_blockers := location_close_blockers(p_location_id);
    if cardinality(v_blockers) > 0 then
      raise exception '% can''t close yet: %. Move, finish or cancel them first', v_store.name, array_to_string(v_blockers, ', ')
        using errcode = '22023';
    end if;
  end if;

  update locations set is_active = p_active where id = p_location_id;
end;
$$;
revoke all on function set_location_active(uuid, boolean) from public, anon;
grant execute on function set_location_active(uuid, boolean) to authenticated;

-- 3. Frames at a closed store ----------------------------------------------------------------
-- refuse_closed_location (0165) leaves a row that keeps its store alone, so a
-- frame coming back into stock where it was needs its own check. Internal.
create or replace function refuse_frame_at_closed_location()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_name text;
begin
  select name into v_name from locations where id = new.location_id and not is_active;
  if found then
    raise exception '% is closed, so this frame can''t go back in stock there', v_name using errcode = '22023';
  end if;
  return new;
end;
$$;
revoke all on function refuse_frame_at_closed_location() from public, anon, authenticated;
drop trigger if exists trg_refuse_frame_at_closed_location on product_units;
create trigger trg_refuse_frame_at_closed_location before update of status on product_units
  for each row when (new.status in ('in_stock', 'demo', 'assigned') and old.status not in ('in_stock', 'demo', 'assigned'))
  execute function refuse_frame_at_closed_location();
