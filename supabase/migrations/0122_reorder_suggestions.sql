-- =============================================================================
-- 0122_reorder_suggestions.sql — what to reorder, by vendor (AceStock, Phase 4C)
--
-- Adds report_reorder_suggestions(weeks, time_zone): every active product with
-- a reorder point whose stock on hand, or available (on hand less string
-- promised to open jobs), is at or below it. For each:
--   • its default vendor (none → listed last, to pick one when ordering);
--   • on hand, available and the reorder point;
--   • on order: what's still open on sent or draft purchase orders;
--   • sold over the last N weeks (whole days in the shop's time zone, less
--     what came back);
--   • a suggested quantity: enough to cover the reorder point plus N weeks of
--     sales, less what's available and already on order (never below 0;
--     rounded up to a whole unit). It's a starting point; the admin edits it.
--
-- Like the 4A reports: invoker rights, admins only. Re-runnable.
-- =============================================================================

create or replace function report_reorder_suggestions(p_weeks integer, p_time_zone text)
returns table (
  product_id     uuid,
  product        text,
  brand          text,
  vendor_id      uuid,
  vendor         text,
  vendor_sku     text,
  is_serialized  boolean,
  cost           numeric,
  reorder_point  integer,
  on_hand        numeric,
  available      numeric,
  on_order       numeric,
  sold           numeric,
  suggested_qty  numeric
)
language plpgsql
stable
set search_path = public, pg_temp
as $$
#variable_conflict use_column
declare
  v_from timestamptz;
begin
  perform require_admin();
  if p_weeks is null or p_weeks < 1 or p_weeks > 52 then
    raise exception 'Choose between 1 and 52 weeks of sales' using errcode = '22023';
  end if;
  if p_time_zone is null or not is_time_zone(p_time_zone) then
    raise exception 'Unknown time zone: %', p_time_zone using errcode = '22023';
  end if;
  -- From the start of the day N weeks ago, in the shop's time zone, to now.
  v_from := (((now() at time zone p_time_zone)::date - p_weeks * 7)::timestamp) at time zone p_time_zone;

  return query
  with sold_qty as (
    select sl.product_id as pid, sum(sl.qty)::numeric as qty
      from sale_lines sl
      join sales s on s.id = sl.sale_id
     where s.sold_at >= v_from and sl.product_id is not null
     group by sl.product_id
  ), returned_qty as (
    select sl.product_id as pid, sum(rl.qty)::numeric as qty
      from refund_lines rl
      join refunds r on r.id = rl.refund_id
      join sale_lines sl on sl.id = rl.sale_line_id
     where r.refunded_at >= v_from and sl.product_id is not null
     group by sl.product_id
  ), ordered as (
    select l.product_id as pid, sum(l.qty_ordered - l.qty_received) as qty
      from po_lines l
      join purchase_orders o on o.id = l.purchase_order_id
     where o.status in ('draft', 'sent')
     group by l.product_id
  ), low as (
    select p.id, p.brand, p.name, p.vendor_id, p.vendor_sku, p.is_serialized, p.cost, p.reorder_point,
           pa.on_hand, pa.available,
           coalesce(o.qty, 0) as on_order,
           greatest(coalesce(sq.qty, 0) - coalesce(rq.qty, 0), 0) as sold
      from products p
      join product_available pa on pa.product_id = p.id
      left join ordered o on o.pid = p.id
      left join sold_qty sq on sq.pid = p.id
      left join returned_qty rq on rq.pid = p.id
     where p.is_active
       and p.reorder_point is not null
       and (pa.on_hand <= p.reorder_point or pa.available <= p.reorder_point)
  )
  select l.id,
         trim(coalesce(l.brand, '') || ' ' || l.name),
         nullif(trim(l.brand), ''),
         l.vendor_id,
         v.name,
         l.vendor_sku,
         l.is_serialized,
         l.cost,
         l.reorder_point,
         l.on_hand,
         l.available,
         l.on_order,
         l.sold,
         greatest(ceil(l.reorder_point + l.sold - l.available - l.on_order), 0)
    from low l
    left join vendors v on v.id = l.vendor_id
   order by v.name nulls last, l.vendor_id, l.brand nulls last, l.name, l.id;
end;
$$;
revoke all on function report_reorder_suggestions(integer, text) from public, anon;
grant execute on function report_reorder_suggestions(integer, text) to authenticated;
