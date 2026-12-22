-- =============================================================================
-- 0159_stock_transfers.sql — sending stock to another store (AceStock, Phase 6D)
--
--   1. stock_transfers (TR-1001 up), stock_transfer_lines (counted items) and
--      stock_transfer_units (racquet frames). A transfer is a draft, then sent,
--      then received (0160), or cancelled while still a draft.
--   2. Frames gain the status in_transit: on the way, in neither store's stock.
--      Selling, lending, retiring and counting already need another status.
--   3. stock_transfer_id on inventory_txns and unit_status_changes, like
--      stock_count_id, so each movement points at its transfer.
--   4. save_stock_transfer, send_stock_transfer and cancel_stock_transfer.
--      Sending takes the items out of the sending store: a "transfer" −qty
--      for counted items, in_transit for frames. Lock order is transfer →
--      products by id → frames by id, as in a sale, so two stores sending each
--      other the same products never deadlock.
--   5. Frame history says where a frame went: a move between stores records
--      "Moved from Main store to Eastside" (6D review: it read in_stock →
--      in_stock), and a transfer names itself.
--
-- Nothing shows while there is one store: a transfer needs a store to send to.
-- Re-runnable.
-- =============================================================================

-- 1. Transfers ---------------------------------------------------------------------
create sequence if not exists stock_transfer_number_seq start with 1001;

create table if not exists stock_transfers (
  id                uuid primary key default gen_random_uuid(),
  number            integer not null unique default nextval('stock_transfer_number_seq'),
  from_location_id  uuid not null default current_location_id() references locations (id),
  to_location_id    uuid not null references locations (id),
  status            text not null default 'draft' check (status in ('draft', 'sent', 'received', 'cancelled')),
  note              text check (char_length(note) <= 1000),
  created_by        uuid default auth.uid() references profiles (id),
  created_at        timestamptz not null default now(),
  updated_at        timestamptz not null default now(),
  sent_at           timestamptz,
  sent_by           uuid references profiles (id),
  received_at       timestamptz,
  received_by       uuid references profiles (id),
  cancelled_at      timestamptz,
  cancelled_by      uuid references profiles (id),
  constraint ck_stock_transfers_stores check (from_location_id <> to_location_id),
  constraint ck_stock_transfers_sent check ((status in ('sent', 'received')) = (sent_at is not null)),
  constraint ck_stock_transfers_received check ((status = 'received') = (received_at is not null)),
  constraint ck_stock_transfers_cancelled check ((status = 'cancelled') = (cancelled_at is not null))
);
alter sequence stock_transfer_number_seq owned by stock_transfers.number;
comment on table stock_transfers is 'Stock sent from one store to another, numbered TR-<number> (0159)';
create index if not exists idx_stock_transfers_from on stock_transfers (from_location_id, status);
create index if not exists idx_stock_transfers_to on stock_transfers (to_location_id, status);

drop trigger if exists trg_stock_transfers_updated_at on stock_transfers;
create trigger trg_stock_transfers_updated_at before update on stock_transfers
  for each row execute function set_updated_at();

alter table stock_transfers enable row level security;
drop policy if exists stock_transfers_staff_select on stock_transfers;
create policy stock_transfers_staff_select on stock_transfers for select to authenticated using (is_staff());
revoke all on stock_transfers from anon, authenticated;
grant select on stock_transfers to authenticated;
revoke all on sequence stock_transfer_number_seq from anon, authenticated;

drop trigger if exists trg_enforce_staff_writer on stock_transfers;
create trigger trg_enforce_staff_writer before insert or update or delete on stock_transfers
  for each statement execute function enforce_staff_writer();

-- Counted items: how many were sent, and what became of them (0160).
create table if not exists stock_transfer_lines (
  id                 uuid primary key default gen_random_uuid(),
  stock_transfer_id  uuid not null references stock_transfers (id) on delete cascade,
  product_id         uuid not null references products (id),
  qty_sent           numeric(14, 3) not null check (qty_sent > 0 and qty_sent <= 99999),
  qty_received       numeric(14, 3) not null default 0 check (qty_received >= 0),
  qty_returned       numeric(14, 3) not null default 0 check (qty_returned >= 0),
  qty_lost           numeric(14, 3) not null default 0 check (qty_lost >= 0),
  unit_cost          numeric(12, 2) check (unit_cost >= 0),
  constraint ck_stock_transfer_lines_accounted check (qty_received + qty_returned + qty_lost <= qty_sent),
  constraint uq_stock_transfer_lines_product unique (stock_transfer_id, product_id)
);
comment on table stock_transfer_lines is 'Counted items on a transfer: sent, then received, returned or lost (0159)';
create index if not exists idx_stock_transfer_lines_product on stock_transfer_lines (product_id);

alter table stock_transfer_lines enable row level security;
drop policy if exists stock_transfer_lines_staff_select on stock_transfer_lines;
create policy stock_transfer_lines_staff_select on stock_transfer_lines for select to authenticated using (is_staff());
revoke all on stock_transfer_lines from anon, authenticated;
grant select on stock_transfer_lines to authenticated;

drop trigger if exists trg_enforce_staff_writer on stock_transfer_lines;
create trigger trg_enforce_staff_writer before insert or update or delete on stock_transfer_lines
  for each statement execute function enforce_staff_writer();

-- Racquet frames: the status each had before it went, and its outcome (0160).
create table if not exists stock_transfer_units (
  stock_transfer_id  uuid not null references stock_transfers (id) on delete cascade,
  product_unit_id    uuid not null references product_units (id),
  status_before      text check (status_before in ('in_stock', 'demo')),
  outcome            text check (outcome in ('received', 'returned', 'lost')),
  outcome_at         timestamptz,
  outcome_by         uuid references profiles (id),
  primary key (stock_transfer_id, product_unit_id),
  constraint ck_stock_transfer_units_outcome check ((outcome is null) = (outcome_at is null))
);
comment on table stock_transfer_units is 'Racquet frames on a transfer (0159)';
create index if not exists idx_stock_transfer_units_unit on stock_transfer_units (product_unit_id);

alter table stock_transfer_units enable row level security;
drop policy if exists stock_transfer_units_staff_select on stock_transfer_units;
create policy stock_transfer_units_staff_select on stock_transfer_units for select to authenticated using (is_staff());
revoke all on stock_transfer_units from anon, authenticated;
grant select on stock_transfer_units to authenticated;

drop trigger if exists trg_enforce_staff_writer on stock_transfer_units;
create trigger trg_enforce_staff_writer before insert or update or delete on stock_transfer_units
  for each statement execute function enforce_staff_writer();

-- 2. On the way --------------------------------------------------------------------
alter table product_units drop constraint if exists product_units_status_check;
alter table product_units add constraint product_units_status_check
  check (status in ('in_stock', 'sold', 'demo', 'assigned', 'retired', 'in_transit'));

-- 3. Movements point at their transfer -----------------------------------------------
alter table inventory_txns add column if not exists stock_transfer_id uuid references stock_transfers (id);
create index if not exists idx_inventory_txns_stock_transfer on inventory_txns (stock_transfer_id)
  where stock_transfer_id is not null;
alter table unit_status_changes add column if not exists stock_transfer_id uuid references stock_transfers (id);
create index if not exists idx_unit_status_changes_stock_transfer on unit_status_changes (stock_transfer_id)
  where stock_transfer_id is not null;

-- 5. Frame history says where a frame went (restated from 0153) ---------------------------
create or replace function public.log_unit_status()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if tg_op = 'UPDATE' and new.status is not distinct from old.status
     and new.location_id is not distinct from old.location_id then
    return new;
  end if;
  insert into unit_status_changes (product_unit_id, from_status, to_status, reason, sale_id, refund_id, changed_by,
                                   stock_count_id, location_id, stock_transfer_id)
  values (
    new.id,
    case when tg_op = 'UPDATE' then old.status end,
    new.status,
    coalesce(
      nullif(current_setting('acestock.unit_status_reason', true), ''),
      -- A frame that changes stores says so (0159).
      case when tg_op = 'UPDATE' and new.location_id is distinct from old.location_id then
        'Moved from ' || (select name from locations where id = old.location_id)
        || ' to ' || (select name from locations where id = new.location_id)
      end),
    case when new.status = 'sold' then new.sale_id end,
    nullif(current_setting('acestock.unit_refund_id', true), '')::uuid,
    auth.uid(),
    nullif(current_setting('acestock.unit_stock_count_id', true), '')::uuid,
    new.location_id,
    nullif(current_setting('acestock.unit_stock_transfer_id', true), '')::uuid
  );
  return new;
end;
$function$;
revoke all on function log_unit_status() from public, anon, authenticated;

-- 4. Preparing, sending and cancelling -------------------------------------------------

-- A transfer's label, "TR-1001", as shown everywhere.
create or replace function stock_transfer_label(p_number integer)
returns text
language sql
immutable
set search_path = public, pg_temp
as $$
  select 'TR-' || p_number;
$$;
revoke all on function stock_transfer_label(integer) from public, anon;
grant execute on function stock_transfer_label(integer) to authenticated;

-- Locks a transfer for a change at the sending store while it's a draft.
create or replace function lock_draft_transfer(p_transfer_id uuid)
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
  if v_transfer.status <> 'draft' then
    raise exception '% has already been %', stock_transfer_label(v_transfer.number), v_transfer.status
      using errcode = '22023';
  end if;
  if v_transfer.from_location_id is distinct from current_location_id() then
    raise exception '% is being sent from %: change it there', stock_transfer_label(v_transfer.number),
      (select name from locations where id = v_transfer.from_location_id)
      using errcode = '22023';
  end if;
  return v_transfer;
end;
$$;
revoke all on function lock_draft_transfer(uuid) from public, anon, authenticated;

-- Saves a draft: where it goes, the counted items ([{product_id, qty}]), the
-- frames ([unit id, …]) and a note. With no id, starts a new transfer from
-- this register's store. Each save replaces the draft's items.
create or replace function save_stock_transfer(p_transfer_id uuid, p_to_location_id uuid, p_lines jsonb,
                                               p_unit_ids jsonb, p_note text default null)
returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_transfer stock_transfers%rowtype;
  v_from     uuid := current_location_id();
  v_line     jsonb;
  v_product  products%rowtype;
  v_qty      numeric;
  v_unit     product_units%rowtype;
  v_unit_id  uuid;
begin
  perform require_staff();
  if p_to_location_id is null then
    raise exception 'Choose which store to send it to' using errcode = '22023';
  end if;
  if p_to_location_id = v_from then
    raise exception 'Choose another store: this is where it''s being sent from' using errcode = '22023';
  end if;
  if not exists (select 1 from locations where id = p_to_location_id and is_active) then
    raise exception 'That store isn''t in use' using errcode = '22023';
  end if;
  if char_length(btrim(p_note)) > 1000 then
    raise exception 'Keep the note to 1000 characters' using errcode = '22023';
  end if;
  if p_lines is not null and jsonb_typeof(p_lines) <> 'array'
     or p_unit_ids is not null and jsonb_typeof(p_unit_ids) <> 'array' then
    raise exception 'Items must be lists' using errcode = '22023';
  end if;

  if p_transfer_id is null then
    insert into stock_transfers (from_location_id, to_location_id, note)
    values (v_from, p_to_location_id, nullif(btrim(p_note), ''))
    returning * into v_transfer;
  else
    v_transfer := lock_draft_transfer(p_transfer_id);
    update stock_transfers set to_location_id = p_to_location_id, note = nullif(btrim(p_note), '')
     where id = v_transfer.id;
    delete from stock_transfer_lines where stock_transfer_id = v_transfer.id;
    delete from stock_transfer_units where stock_transfer_id = v_transfer.id;
  end if;

  for v_line in select value from jsonb_array_elements(coalesce(p_lines, '[]')) loop
    select * into v_product from products where id = (v_line ->> 'product_id')::uuid;
    if not found then
      raise exception 'Unknown product %', v_line ->> 'product_id' using errcode = 'P0002';
    end if;
    if v_product.is_serialized then
      raise exception '% is tracked by frame: add the frames themselves',
        trim(coalesce(v_product.brand || ' ', '') || v_product.name) using errcode = '22023';
    end if;
    v_qty := (v_line ->> 'qty')::numeric;
    perform require_half_units(v_qty, 'Quantity');
    if v_qty is null or v_qty <= 0 or v_qty > 99999 then
      raise exception 'Enter how many % to send (up to 99,999)',
        trim(coalesce(v_product.brand || ' ', '') || v_product.name) using errcode = '22023';
    end if;
    if exists (select 1 from stock_transfer_lines where stock_transfer_id = v_transfer.id and product_id = v_product.id) then
      raise exception '% is on the list twice', trim(coalesce(v_product.brand || ' ', '') || v_product.name)
        using errcode = '22023';
    end if;
    insert into stock_transfer_lines (stock_transfer_id, product_id, qty_sent)
    values (v_transfer.id, v_product.id, v_qty);
  end loop;

  for v_unit_id in select (value #>> '{}')::uuid from jsonb_array_elements(coalesce(p_unit_ids, '[]')) loop
    select * into v_unit from product_units where id = v_unit_id;
    if not found then
      raise exception 'Unknown frame %', v_unit_id using errcode = 'P0002';
    end if;
    if v_unit.location_id is distinct from v_from then
      raise exception 'Frame % is at %, not here', coalesce(v_unit.barcode, v_unit.id::text),
        (select name from locations where id = v_unit.location_id) using errcode = '22023';
    end if;
    if exists (select 1 from stock_transfer_units where stock_transfer_id = v_transfer.id and product_unit_id = v_unit_id) then
      raise exception 'Frame % is on the list twice', coalesce(v_unit.barcode, v_unit.id::text)
        using errcode = '22023';
    end if;
    insert into stock_transfer_units (stock_transfer_id, product_unit_id) values (v_transfer.id, v_unit_id);
  end loop;

  return v_transfer.id;
end;
$$;
comment on function save_stock_transfer(uuid, uuid, jsonb, jsonb, text) is
  'Saves a draft transfer from this register''s store: where to, counted items, frames and a note (0159)';
revoke all on function save_stock_transfer(uuid, uuid, jsonb, jsonb, text) from public, anon;
grant execute on function save_stock_transfer(uuid, uuid, jsonb, jsonb, text) to authenticated;

-- Sends a draft: its items leave this store and are on the way.
create or replace function send_stock_transfer(p_transfer_id uuid)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_transfer stock_transfers%rowtype;
  v_to_name  text;
  v_line     record;
  v_unit     record;
  v_on_hand  numeric;
  v_block    boolean := coalesce((select block_oversell from settings where id), false);
begin
  perform require_staff();
  v_transfer := lock_draft_transfer(p_transfer_id);
  if not exists (select 1 from stock_transfer_lines where stock_transfer_id = v_transfer.id)
     and not exists (select 1 from stock_transfer_units where stock_transfer_id = v_transfer.id) then
    raise exception 'Add something to send first' using errcode = '22023';
  end if;
  select name into v_to_name from locations where id = v_transfer.to_location_id and is_active;
  if not found then
    raise exception 'That store isn''t in use any more: choose another' using errcode = '22023';
  end if;

  -- Products in id order, then frames in id order: the order a sale locks them.
  perform 1 from products p
   where p.id in (select product_id from stock_transfer_lines where stock_transfer_id = v_transfer.id
                  union
                  select u.product_id from stock_transfer_units t join product_units u on u.id = t.product_unit_id
                   where t.stock_transfer_id = v_transfer.id)
   order by p.id
     for no key update;
  perform 1 from product_units u
   where u.id in (select product_unit_id from stock_transfer_units where stock_transfer_id = v_transfer.id)
   order by u.id
     for update;

  for v_line in
    select l.id, l.product_id, l.qty_sent, p.cost, trim(coalesce(p.brand || ' ', '') || p.name) as name
      from stock_transfer_lines l join products p on p.id = l.product_id
     where l.stock_transfer_id = v_transfer.id
     order by l.product_id
  loop
    if v_block then
      select coalesce(sum(qty), 0) into v_on_hand from inventory_txns
       where product_id = v_line.product_id and location_id = v_transfer.from_location_id;
      if v_on_hand < v_line.qty_sent then
        raise exception 'Only % of % on hand here', trim_scale(v_on_hand), v_line.name using errcode = '22023';
      end if;
    end if;
    insert into inventory_txns (txn_type, product_id, qty, unit_cost, note, location_id, stock_transfer_id)
    values ('transfer', v_line.product_id, -v_line.qty_sent, v_line.cost,
            'Sent to ' || v_to_name || ' on ' || stock_transfer_label(v_transfer.number),
            v_transfer.from_location_id, v_transfer.id);
    update stock_transfer_lines set unit_cost = v_line.cost where id = v_line.id;
  end loop;

  perform set_config('acestock.unit_status_reason',
                     'Sent to ' || v_to_name || ' on ' || stock_transfer_label(v_transfer.number), true);
  perform set_config('acestock.unit_stock_transfer_id', v_transfer.id::text, true);
  for v_unit in
    select u.id, u.status, u.location_id, coalesce(u.barcode, 'without a barcode') as code
      from stock_transfer_units t join product_units u on u.id = t.product_unit_id
     where t.stock_transfer_id = v_transfer.id
     order by u.id
  loop
    if v_unit.location_id is distinct from v_transfer.from_location_id then
      raise exception 'Frame % is at % now, not here', v_unit.code,
        (select name from locations where id = v_unit.location_id) using errcode = '22023';
    end if;
    if v_unit.status not in ('in_stock', 'demo') then
      raise exception 'Frame % is %, so it can''t be sent', v_unit.code,
        case v_unit.status when 'assigned' then 'out on a demo loan'
                           when 'in_transit' then 'already on the way somewhere'
                           else v_unit.status end
        using errcode = '22023';
    end if;
    update stock_transfer_units set status_before = v_unit.status
     where stock_transfer_id = v_transfer.id and product_unit_id = v_unit.id;
    update product_units set status = 'in_transit', updated_at = now() where id = v_unit.id;
  end loop;
  perform set_config('acestock.unit_status_reason', '', true);
  perform set_config('acestock.unit_stock_transfer_id', '', true);

  update stock_transfers set status = 'sent', sent_at = now(), sent_by = auth.uid() where id = v_transfer.id;
end;
$$;
comment on function send_stock_transfer(uuid) is 'Sends a draft transfer: its items leave this store and are on the way (0159)';
revoke all on function send_stock_transfer(uuid) from public, anon;
grant execute on function send_stock_transfer(uuid) to authenticated;

-- Cancels a draft. A sent transfer is finished instead (0160).
create or replace function cancel_stock_transfer(p_transfer_id uuid)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_transfer stock_transfers%rowtype;
begin
  perform require_staff();
  v_transfer := lock_draft_transfer(p_transfer_id);
  update stock_transfers set status = 'cancelled', cancelled_at = now(), cancelled_by = auth.uid()
   where id = v_transfer.id;
end;
$$;
comment on function cancel_stock_transfer(uuid) is 'Cancels a draft transfer (0159)';
revoke all on function cancel_stock_transfer(uuid) from public, anon;
grant execute on function cancel_stock_transfer(uuid) to authenticated;
