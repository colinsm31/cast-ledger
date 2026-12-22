-- =============================================================================
-- 0153_location_on_records.sql — every record knows its store
-- (AceStock, Phase 6D)
--
-- Adds:
--   1. location_id on stock history and racquet frames (where the frame is),
--      and on sales, refunds, gift card and store credit entries, drawers, day
--      closes, string jobs, demo loans, held tickets, stock counts, purchase
--      orders and deliveries, and imports. Everything recorded so far belongs
--      to the first store. A new record takes the register's store
--      (current_location_id) unless the function writing it says otherwise.
--
--      The column is added with the first store's id as its default, which
--      fills existing rows without running any trigger, so no updated_at,
--      history or total changes. The default is then current_location_id(). A
--      default rather than a trigger, because defaults are set before any
--      trigger runs, and the closed-day and drawer checks need the store.
--   2. unit_status_changes.location_id — where a frame was after each change
--      (null before this). A move between stores is recorded too.
--   3. location_stock and location_available — on hand, reserved and available
--      by store. product_stock and product_available still mean every store
--      together.
--
-- inventory_txns.location, a free-text column nothing ever filled, stays
-- unused. Re-runnable.
-- =============================================================================

-- 1. Columns ----------------------------------------------------------------------
do $$
declare
  v_first uuid := (select id from locations order by created_at, id limit 1);
  v_table text;
begin
  foreach v_table in array array[
    'inventory_txns', 'product_units',
    'sales', 'refunds', 'gift_card_txns', 'store_credit_txns',
    'drawers', 'day_closes',
    'string_jobs', 'demo_loans', 'held_tickets',
    'stock_counts', 'purchase_orders', 'po_receipts', 'import_batches'
  ] loop
    execute format('alter table %I add column if not exists location_id uuid not null default %L references locations (id)',
                   v_table, v_first);
    execute format('alter table %I alter column location_id set default current_location_id()', v_table);
  end loop;
end $$;

comment on column inventory_txns.location_id is 'The store whose stock moved (0153)';
comment on column inventory_txns.location is 'Never used; see location_id (0153)';
comment on column product_units.location_id is 'The store the frame is in, or was sold or lent from (0153)';
comment on column sales.location_id is 'The store that rang the sale (0153)';
comment on column refunds.location_id is 'The store that took the return and gave the money back (0153)';
comment on column string_jobs.location_id is 'The store stringing the job, whose strings it reserves and uses (0153)';
comment on column demo_loans.location_id is 'The store the demo was lent from (0153)';
comment on column purchase_orders.location_id is 'The store the order is delivered to (0153)';

create index if not exists idx_inventory_txns_product_location on inventory_txns (product_id, location_id);
create index if not exists idx_product_units_location on product_units (location_id, product_id, status);
create index if not exists idx_sales_location on sales (location_id, sold_at);
create index if not exists idx_refunds_location on refunds (location_id, refunded_at);
create index if not exists idx_string_jobs_location on string_jobs (location_id, status);

-- 2. A frame's history says where it was --------------------------------------------
alter table unit_status_changes add column if not exists location_id uuid references locations (id);
comment on column unit_status_changes.location_id is 'The store the frame was in after this change; null before 0153';

create or replace function log_unit_status()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
begin
  if tg_op = 'UPDATE' and new.status is not distinct from old.status
     and new.location_id is not distinct from old.location_id then
    return new;
  end if;
  insert into unit_status_changes (product_unit_id, from_status, to_status, reason, sale_id, refund_id, changed_by,
                                   stock_count_id, location_id)
  values (
    new.id,
    case when tg_op = 'UPDATE' then old.status end,
    new.status,
    nullif(current_setting('acestock.unit_status_reason', true), ''),
    case when new.status = 'sold' then new.sale_id end,
    nullif(current_setting('acestock.unit_refund_id', true), '')::uuid,
    auth.uid(),
    nullif(current_setting('acestock.unit_stock_count_id', true), '')::uuid,
    new.location_id
  );
  return new;
end;
$$;
revoke all on function log_unit_status() from public, anon, authenticated;

drop trigger if exists trg_log_unit_status on product_units;
create trigger trg_log_unit_status
  after insert or update of status, location_id on product_units
  for each row execute function log_unit_status();

-- 3. Stock by store --------------------------------------------------------------------
-- A row for each product at each store in use, and at a closed store that
-- still has any.
create or replace view location_stock with (security_invoker = true) as
select p.id as product_id,
       l.id as location_id,
       x.on_hand,
       p.reorder_point,
       (p.reorder_point is not null and x.on_hand <= p.reorder_point) as is_low
  from products p
 cross join locations l
  left join (select product_id, location_id, sum(qty) as qty
               from inventory_txns group by product_id, location_id) t
         on t.product_id = p.id and t.location_id = l.id and not p.is_serialized
  left join (select product_id, location_id, count(*) as qty
               from product_units where status = 'in_stock' group by product_id, location_id) u
         on u.product_id = p.id and u.location_id = l.id and p.is_serialized
 cross join lateral (select coalesce(t.qty, u.qty, 0)::numeric as on_hand) x
 where l.is_active or x.on_hand <> 0;
comment on view location_stock is 'On hand and low stock for each product at each store (0153)';

create or replace view location_available with (security_invoker = true) as
select s.product_id,
       s.location_id,
       s.on_hand,
       coalesce(c.committed, 0) as committed,
       s.on_hand - coalesce(c.committed, 0) as available
  from location_stock s
  left join (
    select x.product_id, x.location_id, count(*)::int as committed
      from (select id, location_id, main_product_id as product_id
              from string_jobs where status = 'entered' and main_product_id is not null
            union
            select id, location_id, cross_product_id
              from string_jobs where status = 'entered' and cross_product_id is not null) x
     group by x.product_id, x.location_id
  ) c on c.product_id = s.product_id and c.location_id = s.location_id;
comment on view location_available is 'On hand, reserved for string jobs, and available, by store (0153)';

revoke all on location_stock, location_available from anon, authenticated;
grant select on location_stock, location_available to authenticated;
