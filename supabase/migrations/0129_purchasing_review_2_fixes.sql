-- =============================================================================
-- 0129_purchasing_review_2_fixes.sql — fixes from the second 4C review
-- (AceStock, Phase 4C review)
--
-- Before:
--   • receive_purchase_order locked the order's products FOR UPDATE (0126).
--     Every sale line, stock entry and order line referring to a product takes a
--     key-share lock on it, which FOR UPDATE blocks: a sale ringing products B
--     then A while a delivery locked A then B could deadlock.
--   • A barcode already on a unit gave a raw duplicate-key error when receiving.
--   • The 5-an-hour cap on emailing an order counted resends wrongly (missed,
--     or counted for life).
--   • Any line on a cancelled order, or one closed with nothing received, kept a
--     product from switching between counted and unit tracking.
--   • The stringing report took off string-change give-backs made after a
--     refund, so an earlier period's figure could change later.
-- Now:
--   1. receive_purchase_order (as in 0127): locks FOR NO KEY UPDATE; names a
--      barcode already in use; marks its cost changes as receiving (for 0130).
--   2. notifications.send_times: each time a message is queued (first send and
--      every resend). purchase_order_emails_last_hour(order) counts them;
--      queue_purchase_order_email (as in 0123) and resend_notification (as in
--      0125, which also locks the order) use it.
--   3. product_has_stock_history (as in 0126): only open orders or received
--      lines count.
--   4. report_stringing_summary (as in 0128): only give-backs before the refund.
-- Re-runnable.
-- =============================================================================

-- 1. Receiving --------------------------------------------------------------------------
create or replace function receive_purchase_order(p_po_id uuid, p_lines jsonb, p_note text)
returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_po        purchase_orders%rowtype;
  v_receipt   uuid;
  v_el        jsonb;
  v_line      po_lines%rowtype;
  v_product   products%rowtype;
  v_name      text;
  v_qty       numeric;
  v_cost      numeric;
  v_open      numeric;
  v_code      text;
  v_codes     text[];
  v_txn       uuid;
  v_seen      uuid[] := '{}';
  v_all_codes text[] := '{}';
  v_count     integer := 0;
begin
  perform require_staff();

  select * into v_po from purchase_orders where id = p_po_id for update;
  if not found then
    raise exception 'Purchase order not found' using errcode = 'P0002';
  end if;
  if v_po.status = 'draft' then
    raise exception 'PO-% is still a draft; an admin marks it sent before it''s received', v_po.number
      using errcode = '22023';
  end if;
  if v_po.status <> 'sent' then
    raise exception 'PO-% is %; nothing more can be received on it', v_po.number, v_po.status
      using errcode = '22023';
  end if;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' then
    raise exception 'Enter what arrived' using errcode = '22023';
  end if;
  if char_length(btrim(coalesce(p_note, ''))) > 500 then
    raise exception 'Keep the note to 500 characters' using errcode = '22023';
  end if;
  -- Lock the order's products in one order, so two deliveries at once (on
  -- different orders for the same products) can't deadlock on their costs
  -- (0126). "No key update" (0129): a sale's lines only take a key-share lock
  -- on their products, which this doesn't block, so a sale ringing the same
  -- products in another order can't deadlock with a delivery.
  perform 1 from products
   where id in (select product_id from po_lines where purchase_order_id = v_po.id)
   order by id
   for no key update;
  -- The price and cost history (0130) records these cost changes as receiving.
  perform set_config('acestock.cost_source', 'receiving', true);

  insert into po_receipts (purchase_order_id, note)
  values (v_po.id, nullif(btrim(coalesce(p_note, '')), ''))
  returning id into v_receipt;

  for v_el in select value from jsonb_array_elements(p_lines) loop
    if jsonb_typeof(v_el) <> 'object' or jsonb_typeof(v_el -> 'po_line_id') is distinct from 'string'
       or not is_uuid(v_el ->> 'po_line_id') then
      raise exception 'Each received line needs its order line' using errcode = '22023';
    end if;
    select * into v_line from po_lines
     where id = (v_el ->> 'po_line_id')::uuid and purchase_order_id = v_po.id
     for update;
    if not found then
      raise exception 'That line isn''t on PO-%', v_po.number using errcode = '22023';
    end if;
    if v_line.id = any(v_seen) then
      raise exception 'A line was sent twice; send each line once' using errcode = '22023';
    end if;
    v_seen := v_seen || v_line.id;
    select * into v_product from products where id = v_line.product_id;
    v_name := trim(coalesce(v_product.brand || ' ', '') || v_product.name);

    -- How many: one per barcode for a racquet, the typed quantity otherwise.
    if v_product.is_serialized then
      if jsonb_typeof(v_el -> 'barcodes') is distinct from 'array' then
        raise exception '% is tracked by unit; scan each frame (or leave its barcode blank)', v_name
          using errcode = '22023';
      end if;
      if exists (select 1 from jsonb_array_elements(v_el -> 'barcodes') e where jsonb_typeof(e) not in ('string', 'null')) then
        raise exception 'Each barcode for % must be text', v_name using errcode = '22023';
      end if;
      select coalesce(array_agg(nullif(btrim(coalesce(value #>> '{}', '')), '') order by ordinality), '{}')
        into v_codes
        from jsonb_array_elements(v_el -> 'barcodes') with ordinality;
      v_qty := cardinality(v_codes);
      if (select count(*) from unnest(v_codes) c where c is not null)
         <> (select count(distinct c) from unnest(v_codes) c where c is not null) then
        raise exception 'The same barcode was scanned twice for %', v_name using errcode = '22023';
      end if;
      select c into v_code from unnest(v_codes) c where c = any(v_all_codes) limit 1;
      if v_code is not null then
        raise exception 'Barcode % was scanned for two different lines', v_code using errcode = '22023';
      end if;
      v_all_codes := v_all_codes || array_remove(v_codes, null);
    else
      if v_el ? 'barcodes' then
        raise exception '% is counted, not tracked by unit; enter a quantity', v_name using errcode = '22023';
      end if;
      if jsonb_typeof(v_el -> 'qty') is distinct from 'number' then
        raise exception 'Enter how many % arrived', v_name using errcode = '22023';
      end if;
      v_qty := (v_el ->> 'qty')::numeric;
      perform require_half_units(v_qty, 'Quantity');
      if v_qty < 0 then
        raise exception 'The quantity of % can''t be negative', v_name using errcode = '22023';
      end if;
    end if;
    continue when v_qty = 0;

    v_open := v_line.qty_ordered - v_line.qty_received;
    if v_qty > v_open then
      raise exception 'Only % of % % still open on PO-%; an admin can add more to the order first',
        trim_scale(v_open), v_name, case when v_open = 1 then 'is' else 'are' end, v_po.number
        using errcode = '22023';
    end if;

    -- The order's cost, unless another is entered (any staff member, 0127).
    if jsonb_typeof(v_el -> 'unit_cost') = 'number' then
      v_cost := (v_el ->> 'unit_cost')::numeric;
      perform require_cents(v_cost, 'Unit cost');
      if v_cost < 0 then
        raise exception 'The unit cost of % can''t be negative', v_name using errcode = '22023';
      end if;
      if v_cost > 9999999999.99 then
        raise exception 'The unit cost of % is too large', v_name using errcode = '22023';
      end if;
    elsif v_el ? 'unit_cost' and jsonb_typeof(v_el -> 'unit_cost') <> 'null' then
      raise exception 'The unit cost of % must be a number', v_name using errcode = '22023';
    else
      v_cost := v_line.unit_cost;
    end if;

    if v_product.is_serialized then
      v_txn := null;
      foreach v_code in array v_codes loop
        -- A barcode already on a unit is named, not a raw duplicate error (0129).
        if v_code is not null and exists (select 1 from product_units where barcode = v_code) then
          raise exception 'Barcode % is already in use', v_code using errcode = '22023';
        end if;
        insert into product_units (product_id, barcode, po_line_id) values (v_product.id, v_code, v_line.id);
      end loop;
    else
      insert into inventory_txns (txn_type, product_id, qty, unit_cost, note)
      values ('receive', v_product.id, v_qty, v_cost, 'PO-' || v_po.number)
      returning id into v_txn;
    end if;

    insert into po_receipt_lines (po_receipt_id, po_line_id, qty, unit_cost, inventory_txn_id)
    values (v_receipt, v_line.id, v_qty, v_cost, v_txn);
    update po_lines set qty_received = qty_received + v_qty where id = v_line.id;
    if v_cost is not null then
      update products set cost = v_cost where id = v_product.id and cost is distinct from v_cost;
    end if;
    v_count := v_count + 1;
  end loop;

  if v_count = 0 then
    raise exception 'Enter what arrived' using errcode = '22023';
  end if;

  -- Everything in: the order is done.
  if not exists (select 1 from po_lines where purchase_order_id = v_po.id and qty_received < qty_ordered) then
    update purchase_orders set status = 'closed', closed_at = now(), closed_by = auth.uid() where id = v_po.id;
  end if;

  return v_receipt;
end;
$$;
revoke all on function receive_purchase_order(uuid, jsonb, text) from public, anon;
grant execute on function receive_purchase_order(uuid, jsonb, text) to authenticated;

-- 2. Counting an order's emails ---------------------------------------------------------
alter table notifications add column if not exists send_times timestamptz[];
update notifications set send_times = array[created_at] where send_times is null;
alter table notifications alter column send_times set default array[now()];
alter table notifications alter column send_times set not null;
comment on column notifications.send_times is 'Each time the message was queued: first send and every Send again (0129)';

create or replace function purchase_order_emails_last_hour(p_po_id uuid)
returns integer
language sql
stable
set search_path = public, pg_temp
as $$
  select count(*)::integer
    from notifications n
    cross join lateral unnest(n.send_times) as t(sent_at)
   where n.purchase_order_id = p_po_id and t.sent_at > now() - interval '1 hour';
$$;
revoke all on function purchase_order_emails_last_hour(uuid) from public, anon, authenticated;

create or replace function queue_purchase_order_email(p_po_id uuid, p_to text)
returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_to       text := btrim(coalesce(p_to, ''));
  v_po       purchase_orders%rowtype;
  v_shop     text;
  v_recent   integer;
  v_content  jsonb;
  v_id       uuid;
begin
  perform require_purchasing_admin();
  if not is_valid_email(v_to) then
    raise exception 'Enter a valid email address for the vendor' using errcode = '22023';
  end if;
  select * into v_po from purchase_orders where id = p_po_id for update;
  if not found then
    raise exception 'Purchase order not found' using errcode = 'P0002';
  end if;
  if v_po.status not in ('draft', 'sent') then
    raise exception 'PO-% is %; it can''t be emailed', v_po.number, v_po.status using errcode = '22023';
  end if;
  -- Every email to the order in the last hour, first sends and resends (0129).
  v_recent := purchase_order_emails_last_hour(p_po_id);
  if v_recent >= 5 then
    raise exception 'PO-% was already emailed 5 times in the last hour; try again later', v_po.number
      using errcode = '22023';
  end if;

  -- Emailing a draft sends it: mark it first, so the email shows the sent date.
  if v_po.status = 'draft' then
    update purchase_orders set status = 'sent', sent_at = now(), sent_by = auth.uid() where id = v_po.id;
  end if;

  select nullif(btrim(shop_name), '') into v_shop from settings where id;
  v_content := purchase_order_email_content(p_po_id);
  insert into notifications (kind, channel, purchase_order_id, to_address, subject, body, html)
  values ('purchase_order', 'email', p_po_id, v_to,
          format('Purchase order PO-%s%s', v_po.number, coalesce(' from ' || v_shop, '')),
          v_content ->> 'text', v_content ->> 'html')
  returning id into v_id;
  return v_id;
end;
$$;
revoke all on function queue_purchase_order_email(uuid, text) from public, anon;
grant execute on function queue_purchase_order_email(uuid, text) to authenticated;

create or replace function resend_notification(p_id uuid)
returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_row      notifications%rowtype;
  v_customer customers%rowtype;
  v_status   text;
  v_to       text;
  v_finished boolean;
  v_po       purchase_orders%rowtype;
  v_content  jsonb;
begin
  perform require_staff();
  select * into v_row from notifications where id = p_id for update;
  if not found then
    raise exception 'Unknown message %', p_id;
  end if;
  if v_row.status = 'sent' then
    raise exception 'This message was already sent';
  end if;
  if v_row.status = 'sending' and v_row.sending_at >= now() - interval '10 minutes' then
    raise exception 'This message is being sent now; try again in a few minutes';
  end if;
  v_finished := v_row.status in ('failed', 'skipped');
  v_to := v_row.to_address;

  if v_row.kind = 'job_ready' then
    select status into v_status from string_jobs where id = v_row.string_job_id;
    if v_status is null then
      raise exception 'The job was deleted, so there''s nothing to tell the customer';
    end if;
    if v_status <> 'complete' then
      raise exception 'The job is %, so the ready message can''t be sent', v_status;
    end if;
    select * into v_customer from customers where id = v_row.customer_id;
    if not found or not v_customer.is_active then
      raise exception 'This customer is inactive, so they aren''t sent messages';
    end if;
    if v_row.channel = 'email' then
      if not v_customer.email_opt_in or not is_valid_email(v_customer.email) then
        raise exception '% has opted out of emails', v_customer.first_name;
      end if;
      v_to := btrim(v_customer.email);
    else
      if not v_customer.sms_opt_in or phone_e164(v_customer.phone_number) is null then
        raise exception '% has opted out of texts', v_customer.first_name;
      end if;
      v_to := phone_e164(v_customer.phone_number);
    end if;
  end if;

  -- A purchase order email (0125): admins only, while the order is a draft or
  -- sent, within the order's 5 an hour, and rebuilt from the order as it is now.
  if v_row.kind = 'purchase_order' then
    perform require_purchasing_admin();
    -- Locked, so two resends at once count each other (0129).
    select * into v_po from purchase_orders where id = v_row.purchase_order_id for update;
    if not found then
      raise exception 'The purchase order was deleted, so there''s nothing to send';
    end if;
    if v_po.status not in ('draft', 'sent') then
      raise exception 'PO-% is %; it can''t be emailed', v_po.number, v_po.status using errcode = '22023';
    end if;
    -- Every email to the order in the last hour, first sends and resends (0129).
    if purchase_order_emails_last_hour(v_po.id) >= 5 then
      raise exception 'PO-% was already emailed 5 times in the last hour; try again later', v_po.number
        using errcode = '22023';
    end if;
    v_content := purchase_order_email_content(v_po.id);
    update notifications set body = v_content ->> 'text', html = v_content ->> 'html' where id = p_id;
  end if;

  -- A finished message is a new send (new key); a waiting or stuck one is the
  -- same send, so if it did go out, the email service drops the repeat.
  update notifications
     set status = 'queued', to_address = v_to, error = null, provider_id = null,
         sending_at = null, finished_at = null, attempts = 0,
         resend_count = resend_count + case when v_finished then 1 else 0 end,
         send_times = send_times || now()
   where id = p_id;
  return p_id;
end;
$$;
revoke all on function resend_notification(uuid) from public, anon;
grant execute on function resend_notification(uuid) to authenticated;

-- 3. Tracking switch ----------------------------------------------------------------------
create or replace function product_has_stock_history(p_product_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select exists (select 1 from inventory_txns where product_id = p_product_id)
      or exists (select 1 from product_units  where product_id = p_product_id)
      or exists (select 1 from sale_lines     where product_id = p_product_id)
      -- On an open order, or something received on any order (0129): a line on a
      -- cancelled order, or closed with nothing received, doesn't count.
      or exists (select 1 from po_lines l join purchase_orders o on o.id = l.purchase_order_id
                  where l.product_id = p_product_id
                    and (o.status in ('draft', 'sent') or l.qty_received > 0));
$$;
revoke all on function product_has_stock_history(uuid) from public, anon, authenticated;

-- 4. Stringing report ----------------------------------------------------------------------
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
    -- the line when it was rung (0117).
    select sl.id, s.sold_at, sl.qty * sl.unit_price as amount, coalesce(sl.strings_amount, 0) as strings_part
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
                when c.amount - cb.changed_back <= 0 then 0
                else round(rl.qty * rl.unit_price * greatest(c.strings_part - cb.changed_back, 0)
                           / (c.amount - cb.changed_back), 2) end as strings_part
      from refund_lines rl
      join refunds r on r.id = rl.refund_id
      join charge_lines c on c.id = rl.sale_line_id
      -- What string changes had given back on the line by this refund
      -- (0129: later give-backs don't change an earlier period's figure).
      cross join lateral (
        select coalesce(sum(b.qty * b.unit_price), 0) as changed_back
          from refund_lines b
          join refunds rb on rb.id = b.refund_id
         where b.sale_line_id = rl.sale_line_id and b.kind = 'string_change' and rb.refunded_at <= r.refunded_at
      ) cb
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
