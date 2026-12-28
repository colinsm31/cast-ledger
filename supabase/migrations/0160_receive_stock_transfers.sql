-- =============================================================================
-- 0160_receive_stock_transfers.sql — receiving what another store sent (AceStock, Phase 6D)
--
--   1. receive_stock_transfer: the destination store checks in what arrived,
--      all at once or a box at a time. Counted items come in as a "transfer"
--      +qty at the cost they were sent at; frames move to the store and go
--      back to what they were (in stock or demo). When nothing is left on the
--      way, the transfer is received.
--   2. finish_stock_transfer (admins): settles a transfer that won't fully
--      arrive. What is named as returned goes back into the sending store;
--      the rest is lost: written off at the sending store ("Lost in transfer
--      TR-1001") so it shows with the other write-offs, and lost frames are
--      retired.
--   3. stock_on_the_way: what each store is still waiting for, per product.
--
-- Lock order is transfer → products by id → frames by id, as in 0159.
-- Re-runnable.
-- =============================================================================

-- 1. Receiving -------------------------------------------------------------------------

-- Locks a sent transfer. Internal.
create or replace function lock_sent_transfer(p_transfer_id uuid)
returns stock_transfers
language plpgsql
set search_path = public, pg_temp
as $$
declare
  v_transfer stock_transfers%rowtype;
begin
  select * into v_transfer from stock_transfers where id = p_transfer_id for update;
  if not found then
    raise exception 'Transfer not found' using errcode = 'P0002';
  end if;
  if v_transfer.status <> 'sent' then
    raise exception '% is %, not on the way', stock_transfer_label(v_transfer.number),
      case v_transfer.status when 'draft' then 'still a draft' else v_transfer.status end
      using errcode = '22023';
  end if;
  return v_transfer;
end;
$$;
revoke all on function lock_sent_transfer(uuid) from public, anon, authenticated;

-- Locks a transfer's products then its frames, in id order. Internal.
create or replace function lock_transfer_items(p_transfer_id uuid)
returns void
language sql
set search_path = public, pg_temp
as $$
  select 1 from products p
   where p.id in (select product_id from stock_transfer_lines where stock_transfer_id = p_transfer_id
                  union
                  select u.product_id from stock_transfer_units t join product_units u on u.id = t.product_unit_id
                   where t.stock_transfer_id = p_transfer_id)
   order by p.id
     for no key update;
  select 1 from product_units u
   where u.id in (select product_unit_id from stock_transfer_units where stock_transfer_id = p_transfer_id)
   order by u.id
     for update;
$$;
revoke all on function lock_transfer_items(uuid) from public, anon, authenticated;

-- Marks a transfer received once nothing is left on the way. Internal.
create or replace function close_transfer_if_done(p_transfer_id uuid)
returns boolean
language plpgsql
set search_path = public, pg_temp
as $$
begin
  if exists (select 1 from stock_transfer_lines where stock_transfer_id = p_transfer_id
              and qty_received + qty_returned + qty_lost < qty_sent)
     or exists (select 1 from stock_transfer_units where stock_transfer_id = p_transfer_id and outcome is null) then
    return false;
  end if;
  update stock_transfers set status = 'received', received_at = now(), received_by = auth.uid()
   where id = p_transfer_id;
  return true;
end;
$$;
revoke all on function close_transfer_if_done(uuid) from public, anon, authenticated;

-- Checks in what arrived at this store: counted items ([{product_id, qty}])
-- and frames ([unit id, …]). Returns true when the transfer is all in.
create or replace function receive_stock_transfer(p_transfer_id uuid, p_lines jsonb, p_unit_ids jsonb)
returns boolean
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_transfer  stock_transfers%rowtype;
  v_from_name text;
  v_label     text;
  v_item      jsonb;
  v_line      record;
  v_qty       numeric;
  v_unit      record;
  v_unit_id   uuid;
begin
  perform require_staff();
  v_transfer := lock_sent_transfer(p_transfer_id);
  v_label := stock_transfer_label(v_transfer.number);
  if v_transfer.to_location_id is distinct from current_location_id() then
    raise exception '% is going to %: receive it there', v_label,
      (select name from locations where id = v_transfer.to_location_id) using errcode = '22023';
  end if;
  if p_lines is not null and jsonb_typeof(p_lines) <> 'array'
     or p_unit_ids is not null and jsonb_typeof(p_unit_ids) <> 'array' then
    raise exception 'Items must be lists' using errcode = '22023';
  end if;
  if coalesce(jsonb_array_length(p_lines), 0) = 0 and coalesce(jsonb_array_length(p_unit_ids), 0) = 0 then
    raise exception 'Choose what arrived' using errcode = '22023';
  end if;
  select name into v_from_name from locations where id = v_transfer.from_location_id;
  perform lock_transfer_items(v_transfer.id);

  for v_item in select value from jsonb_array_elements(coalesce(p_lines, '[]')) loop
    select l.id, l.qty_sent - l.qty_received - l.qty_returned - l.qty_lost as left_to_come, l.unit_cost,
           l.product_id, trim(coalesce(p.brand || ' ', '') || p.name) as name
      into v_line
      from stock_transfer_lines l join products p on p.id = l.product_id
     where l.stock_transfer_id = v_transfer.id and l.product_id = (v_item ->> 'product_id')::uuid;
    if not found then
      raise exception 'That product isn''t on %', v_label using errcode = '22023';
    end if;
    v_qty := (v_item ->> 'qty')::numeric;
    perform require_half_units(v_qty, 'Quantity');
    if v_qty is null or v_qty <= 0 then
      raise exception 'Enter how many % arrived', v_line.name using errcode = '22023';
    end if;
    if v_qty > v_line.left_to_come then
      raise exception 'Only % of % are still on the way', trim_scale(v_line.left_to_come), v_line.name
        using errcode = '22023';
    end if;
    update stock_transfer_lines set qty_received = qty_received + v_qty where id = v_line.id;
    insert into inventory_txns (txn_type, product_id, qty, unit_cost, note, location_id, stock_transfer_id)
    values ('transfer', v_line.product_id, v_qty, v_line.unit_cost,
            'Received from ' || v_from_name || ' on ' || v_label, v_transfer.to_location_id, v_transfer.id);
  end loop;

  perform set_config('acestock.unit_status_reason', 'Received from ' || v_from_name || ' on ' || v_label, true);
  perform set_config('acestock.unit_stock_transfer_id', v_transfer.id::text, true);
  for v_unit_id in select (value #>> '{}')::uuid from jsonb_array_elements(coalesce(p_unit_ids, '[]')) loop
    select t.status_before, t.outcome, coalesce(u.barcode, 'without a barcode') as code into v_unit
      from stock_transfer_units t join product_units u on u.id = t.product_unit_id
     where t.stock_transfer_id = v_transfer.id and t.product_unit_id = v_unit_id;
    if not found then
      raise exception 'That frame isn''t on %', v_label using errcode = '22023';
    end if;
    if v_unit.outcome is not null then
      raise exception 'Frame % has already been %', v_unit.code, v_unit.outcome using errcode = '22023';
    end if;
    update product_units set status = v_unit.status_before, location_id = v_transfer.to_location_id, updated_at = now()
     where id = v_unit_id;
    update stock_transfer_units set outcome = 'received', outcome_at = now(), outcome_by = auth.uid()
     where stock_transfer_id = v_transfer.id and product_unit_id = v_unit_id;
  end loop;
  perform set_config('acestock.unit_status_reason', '', true);
  perform set_config('acestock.unit_stock_transfer_id', '', true);

  return close_transfer_if_done(v_transfer.id);
end;
$$;
comment on function receive_stock_transfer(uuid, jsonb, jsonb) is
  'Checks in what arrived at the destination store, all at once or in parts (0160)';
revoke all on function receive_stock_transfer(uuid, jsonb, jsonb) from public, anon;
grant execute on function receive_stock_transfer(uuid, jsonb, jsonb) to authenticated;

-- 2. Finishing (admins) ----------------------------------------------------------------------

-- Settles what is still on the way: the counted items ([{product_id, qty}])
-- and frames ([unit id, …]) named go back to the sending store; everything
-- else still on the way is lost.
create or replace function finish_stock_transfer(p_transfer_id uuid, p_returned_lines jsonb, p_returned_unit_ids jsonb)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_transfer stock_transfers%rowtype;
  v_label    text;
  v_item     jsonb;
  v_line     record;
  v_qty      numeric;
  v_unit     record;
  v_unit_id  uuid;
begin
  perform require_staff();
  perform require_admin();
  v_transfer := lock_sent_transfer(p_transfer_id);
  v_label := stock_transfer_label(v_transfer.number);
  if p_returned_lines is not null and jsonb_typeof(p_returned_lines) <> 'array'
     or p_returned_unit_ids is not null and jsonb_typeof(p_returned_unit_ids) <> 'array' then
    raise exception 'Items must be lists' using errcode = '22023';
  end if;
  perform lock_transfer_items(v_transfer.id);

  -- What came back.
  for v_item in select value from jsonb_array_elements(coalesce(p_returned_lines, '[]')) loop
    select l.id, l.qty_sent - l.qty_received - l.qty_returned - l.qty_lost as left_to_come, l.unit_cost,
           l.product_id, trim(coalesce(p.brand || ' ', '') || p.name) as name
      into v_line
      from stock_transfer_lines l join products p on p.id = l.product_id
     where l.stock_transfer_id = v_transfer.id and l.product_id = (v_item ->> 'product_id')::uuid;
    if not found then
      raise exception 'That product isn''t on %', v_label using errcode = '22023';
    end if;
    v_qty := (v_item ->> 'qty')::numeric;
    perform require_half_units(v_qty, 'Quantity');
    if v_qty is null or v_qty <= 0 or v_qty > v_line.left_to_come then
      raise exception 'Enter up to % of % as returned', trim_scale(v_line.left_to_come), v_line.name
        using errcode = '22023';
    end if;
    update stock_transfer_lines set qty_returned = qty_returned + v_qty where id = v_line.id;
    insert into inventory_txns (txn_type, product_id, qty, unit_cost, note, location_id, stock_transfer_id)
    values ('transfer', v_line.product_id, v_qty, v_line.unit_cost, 'Returned from ' || v_label,
            v_transfer.from_location_id, v_transfer.id);
  end loop;

  perform set_config('acestock.unit_status_reason', 'Returned from ' || v_label, true);
  perform set_config('acestock.unit_stock_transfer_id', v_transfer.id::text, true);
  for v_unit_id in select (value #>> '{}')::uuid from jsonb_array_elements(coalesce(p_returned_unit_ids, '[]')) loop
    select t.status_before, t.outcome, coalesce(u.barcode, 'without a barcode') as code into v_unit
      from stock_transfer_units t join product_units u on u.id = t.product_unit_id
     where t.stock_transfer_id = v_transfer.id and t.product_unit_id = v_unit_id;
    if not found then
      raise exception 'That frame isn''t on %', v_label using errcode = '22023';
    end if;
    if v_unit.outcome is not null then
      raise exception 'Frame % has already been %', v_unit.code, v_unit.outcome using errcode = '22023';
    end if;
    update product_units set status = v_unit.status_before, updated_at = now() where id = v_unit_id;
    update stock_transfer_units set outcome = 'returned', outcome_at = now(), outcome_by = auth.uid()
     where stock_transfer_id = v_transfer.id and product_unit_id = v_unit_id;
  end loop;

  -- The rest is lost: back into the sending store, then written off there.
  perform set_config('acestock.unit_status_reason', 'Lost in transfer ' || v_label, true);
  for v_line in
    select l.id, l.product_id, l.unit_cost, l.qty_sent - l.qty_received - l.qty_returned - l.qty_lost as lost
      from stock_transfer_lines l
     where l.stock_transfer_id = v_transfer.id and l.qty_received + l.qty_returned + l.qty_lost < l.qty_sent
     order by l.product_id
  loop
    update stock_transfer_lines set qty_lost = qty_lost + v_line.lost where id = v_line.id;
    insert into inventory_txns (txn_type, product_id, qty, unit_cost, note, location_id, stock_transfer_id)
    values ('transfer', v_line.product_id, v_line.lost, v_line.unit_cost, 'Lost in transfer ' || v_label,
            v_transfer.from_location_id, v_transfer.id),
           ('adjust', v_line.product_id, -v_line.lost, v_line.unit_cost, 'Lost in transfer ' || v_label,
            v_transfer.from_location_id, v_transfer.id);
  end loop;
  update product_units set status = 'retired', updated_at = now()
   where id in (select product_unit_id from stock_transfer_units where stock_transfer_id = v_transfer.id and outcome is null);
  update stock_transfer_units set outcome = 'lost', outcome_at = now(), outcome_by = auth.uid()
   where stock_transfer_id = v_transfer.id and outcome is null;
  perform set_config('acestock.unit_status_reason', '', true);
  perform set_config('acestock.unit_stock_transfer_id', '', true);

  perform close_transfer_if_done(v_transfer.id);
end;
$$;
comment on function finish_stock_transfer(uuid, jsonb, jsonb) is
  'Admins: settles what is still on the way; named items go back to the sender, the rest is lost (0160)';
revoke all on function finish_stock_transfer(uuid, jsonb, jsonb) from public, anon;
grant execute on function finish_stock_transfer(uuid, jsonb, jsonb) to authenticated;

-- 3. On the way ---------------------------------------------------------------------------------
create or replace view stock_on_the_way with (security_invoker = true) as
  select t.to_location_id as location_id, t.from_location_id, x.product_id, sum(x.qty) as qty
    from stock_transfers t
    cross join lateral (
      select l.product_id, l.qty_sent - l.qty_received - l.qty_returned - l.qty_lost as qty
        from stock_transfer_lines l where l.stock_transfer_id = t.id
      union all
      select u.product_id, 1
        from stock_transfer_units su join product_units u on u.id = su.product_unit_id
       where su.stock_transfer_id = t.id and su.outcome is null
    ) x
   where t.status = 'sent' and x.qty > 0
   group by t.to_location_id, t.from_location_id, x.product_id;
comment on view stock_on_the_way is 'What each store is still waiting for from another, per product (0160)';
revoke all on stock_on_the_way from anon, authenticated;
grant select on stock_on_the_way to authenticated;
