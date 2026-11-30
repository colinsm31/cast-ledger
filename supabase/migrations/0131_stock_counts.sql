-- =============================================================================
-- 0131_stock_counts.sql — count the store with a scanner (AceStock, Phase 4D)
--
-- Adds:
--   1. stock_counts — one count of the whole store or part of it (some
--      categories and/or brands), numbered SC-1001, SC-1002… Stored statuses:
--      open → posted, or cancelled. One count is open at a time; several
--      people can scan into it from different registers.
--   2. stock_count_lines — one per product in the count. The products in the
--      count's area are listed when it starts (active ones, and inactive ones
--      that still have stock); a product scanned from outside the area is
--      added as an extra line. counted_qty is what's been counted so far
--      (null = not counted yet); counted_at is when the line was first counted
--      by scanning, or when its number was typed, which posting (0132) uses to
--      allow for sales made while the count goes on.
--   3. stock_count_units — the racquet frames seen in the count, by their own
--      barcode (or ticked by hand for a frame without one).
--   4. start_stock_count(category_ids, brands, note) — any staff member.
--   5. count_stock_scan(count, code) — a product's UPC adds 1; a frame's
--      barcode marks that frame seen. Scans add up, so two people scanning the
--      same product on two shelves both count.
--   6. set_stock_count_qty(count, product, qty) — type a product's number
--      (whole or half units; null clears it).
--   7. set_stock_count_unit_seen(count, unit, seen) — tick a frame by hand.
--   8. stock_count_frames — the frames a count is looking for, seen or not.
--
-- Everyone signed in reads counts; they change only through the functions.
-- Scans lock the count FOR SHARE, so scans from several registers run side by
-- side, while posting or cancelling (0132), which locks it FOR UPDATE, waits
-- for them and they for it. Re-runnable.
-- =============================================================================

-- 1. Counts --------------------------------------------------------------------
create sequence if not exists stock_count_number_seq start with 1001;

create table if not exists stock_counts (
  id            uuid primary key default gen_random_uuid(),
  number        integer not null unique default nextval('stock_count_number_seq'),
  status        text not null default 'open' check (status in ('open', 'posted', 'cancelled')),
  category_ids  uuid[] not null default '{}',
  brands        text[] not null default '{}',
  note          text check (char_length(note) <= 1000),
  started_by    uuid default auth.uid() references profiles (id),
  started_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  posted_at     timestamptz,
  posted_by     uuid references profiles (id),
  cancelled_at  timestamptz,
  cancelled_by  uuid references profiles (id),
  constraint ck_stock_counts_posted check ((status = 'posted') = (posted_at is not null)),
  constraint ck_stock_counts_cancelled check ((status = 'cancelled') = (cancelled_at is not null))
);
alter sequence stock_count_number_seq owned by stock_counts.number;
comment on table stock_counts is 'A count of the store or part of it, numbered SC-<number> (0131)';
-- One open count at a time.
create unique index if not exists uq_stock_counts_one_open on stock_counts ((true)) where status = 'open';
create index if not exists idx_stock_counts_started on stock_counts (started_at desc);

drop trigger if exists trg_stock_counts_updated_at on stock_counts;
create trigger trg_stock_counts_updated_at before update on stock_counts
  for each row execute function set_updated_at();

alter table stock_counts enable row level security;
drop policy if exists stock_counts_staff_select on stock_counts;
create policy stock_counts_staff_select on stock_counts for select to authenticated using (is_staff());
revoke all on stock_counts from anon, authenticated;
grant select on stock_counts to authenticated;
revoke all on sequence stock_count_number_seq from anon, authenticated;

drop trigger if exists trg_enforce_staff_writer on stock_counts;
create trigger trg_enforce_staff_writer before insert or update or delete on stock_counts
  for each statement execute function enforce_staff_writer();

-- 2. Lines -----------------------------------------------------------------------
create table if not exists stock_count_lines (
  id              uuid primary key default gen_random_uuid(),
  stock_count_id  uuid not null references stock_counts (id) on delete cascade,
  product_id      uuid not null references products (id),
  in_area         boolean not null,
  counted_qty     numeric(14, 3) check (counted_qty >= 0 and counted_qty <= 99999),
  counted_at      timestamptz,
  counted_by      uuid references profiles (id),
  reason          text check (char_length(reason) <= 200),
  constraint ck_stock_count_lines_counted check ((counted_qty is null) = (counted_at is null)),
  constraint uq_stock_count_lines_product unique (stock_count_id, product_id)
);
comment on table stock_count_lines is 'What a stock count found of each product (0131)';
create index if not exists idx_stock_count_lines_product on stock_count_lines (product_id);

alter table stock_count_lines enable row level security;
drop policy if exists stock_count_lines_staff_select on stock_count_lines;
create policy stock_count_lines_staff_select on stock_count_lines for select to authenticated using (is_staff());
revoke all on stock_count_lines from anon, authenticated;
grant select on stock_count_lines to authenticated;

drop trigger if exists trg_enforce_staff_writer on stock_count_lines;
create trigger trg_enforce_staff_writer before insert or update or delete on stock_count_lines
  for each statement execute function enforce_staff_writer();

-- 3. Frames seen ------------------------------------------------------------------
create table if not exists stock_count_units (
  stock_count_id   uuid not null references stock_counts (id) on delete cascade,
  product_unit_id  uuid not null references product_units (id),
  seen_at          timestamptz not null default now(),
  seen_by          uuid default auth.uid() references profiles (id),
  primary key (stock_count_id, product_unit_id)
);
comment on table stock_count_units is 'The racquet frames a stock count found (0131)';
create index if not exists idx_stock_count_units_unit on stock_count_units (product_unit_id);

alter table stock_count_units enable row level security;
drop policy if exists stock_count_units_staff_select on stock_count_units;
create policy stock_count_units_staff_select on stock_count_units for select to authenticated using (is_staff());
revoke all on stock_count_units from anon, authenticated;
grant select on stock_count_units to authenticated;

drop trigger if exists trg_enforce_staff_writer on stock_count_units;
create trigger trg_enforce_staff_writer before insert or update or delete on stock_count_units
  for each statement execute function enforce_staff_writer();

-- 4. Internal helpers ----------------------------------------------------------------
-- Whether a product is in a count's area: empty lists mean "all".
create or replace function stock_count_area_has(
  p_category_ids uuid[],
  p_brands       text[],
  p_category_id  uuid,
  p_brand        text
)
returns boolean
language sql
immutable
set search_path = public, pg_temp
as $$
  select (cardinality(p_category_ids) = 0 or p_category_id = any(p_category_ids))
     and (cardinality(p_brands) = 0 or coalesce(btrim(p_brand), '') = any(p_brands));
$$;
revoke all on function stock_count_area_has(uuid[], text[], uuid, text) from public, anon, authenticated;

-- The open count, locked FOR SHARE (scans side by side; posting waits). Refuses
-- a count that's posted, cancelled or unknown.
create or replace function lock_open_stock_count(p_count_id uuid)
returns stock_counts
language plpgsql
set search_path = public, pg_temp
as $$
declare
  v_count stock_counts%rowtype;
begin
  select * into v_count from stock_counts where id = p_count_id for share;
  if not found then
    raise exception 'Stock count not found' using errcode = 'P0002';
  end if;
  if v_count.status <> 'open' then
    raise exception 'SC-% is %; nothing more can be counted in it', v_count.number, v_count.status
      using errcode = '22023';
  end if;
  return v_count;
end;
$$;
revoke all on function lock_open_stock_count(uuid) from public, anon, authenticated;

-- The count's line for a product, added as an extra line when it's from
-- outside the area. Returns the line's id.
create or replace function ensure_stock_count_line(p_count stock_counts, p_product_id uuid)
returns uuid
language plpgsql
set search_path = public, pg_temp
as $$
declare
  v_id uuid;
begin
  select id into v_id from stock_count_lines
   where stock_count_id = p_count.id and product_id = p_product_id;
  if found then
    return v_id;
  end if;
  insert into stock_count_lines (stock_count_id, product_id, in_area)
  select p_count.id, p.id, stock_count_area_has(p_count.category_ids, p_count.brands, p.category_id, p.brand)
    from products p where p.id = p_product_id
  on conflict (stock_count_id, product_id) do nothing
  returning id into v_id;
  if v_id is null then
    -- Added by another register a moment ago.
    select id into v_id from stock_count_lines
     where stock_count_id = p_count.id and product_id = p_product_id;
  end if;
  return v_id;
end;
$$;
revoke all on function ensure_stock_count_line(stock_counts, uuid) from public, anon, authenticated;

-- 5. start_stock_count ------------------------------------------------------------------
create or replace function start_stock_count(
  p_category_ids uuid[],
  p_brands       text[],
  p_note         text
)
returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_categories uuid[];
  v_brands     text[];
  v_note       text := nullif(btrim(coalesce(p_note, '')), '');
  v_open       integer;
  v_count      stock_counts%rowtype;
  v_lines      integer;
begin
  perform require_staff();

  select coalesce(array_agg(distinct c order by c), '{}') into v_categories
    from unnest(coalesce(p_category_ids, '{}')) c where c is not null;
  if exists (select 1 from unnest(v_categories) c where not exists (select 1 from categories where id = c)) then
    raise exception 'One of the chosen categories no longer exists' using errcode = '22023';
  end if;
  -- An empty brand ('') is "(No brand)".
  select coalesce(array_agg(distinct btrim(b) order by btrim(b)), '{}') into v_brands
    from unnest(coalesce(p_brands, '{}')) b where b is not null;
  if char_length(coalesce(v_note, '')) > 1000 then
    raise exception 'Keep the note to 1000 characters' using errcode = '22023';
  end if;

  select number into v_open from stock_counts where status = 'open';
  if found then
    raise exception 'SC-% is still open; post or cancel it before starting another', v_open using errcode = '22023';
  end if;

  begin
    insert into stock_counts (category_ids, brands, note) values (v_categories, v_brands, v_note)
      returning * into v_count;
  exception when unique_violation then
    -- Another register started one at the same moment.
    select number into v_open from stock_counts where status = 'open';
    raise exception 'SC-% is still open; post or cancel it before starting another', v_open using errcode = '22023';
  end;

  insert into stock_count_lines (stock_count_id, product_id, in_area)
  select v_count.id, p.id, true
    from products p
    join product_stock s on s.product_id = p.id
   where stock_count_area_has(v_categories, v_brands, p.category_id, p.brand)
     and (p.is_active or s.on_hand <> 0);
  get diagnostics v_lines = row_count;
  if v_lines = 0 then
    raise exception 'No products are in that part of the store' using errcode = '22023';
  end if;

  return v_count.id;
end;
$$;
revoke all on function start_stock_count(uuid[], text[], text) from public, anon;
grant execute on function start_stock_count(uuid[], text[], text) to authenticated;

-- 6. count_stock_scan ----------------------------------------------------------------------
-- Returns what was counted:
--   {"kind": "product", "product_id", "label", "counted_qty", "in_area"}
--   {"kind": "unit", "unit_id", "product_id", "label", "barcode", "unit_status",
--    "already_seen", "in_area"}
create or replace function count_stock_scan(p_count_id uuid, p_code text)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_count   stock_counts%rowtype;
  v_match   record;
  v_line_id uuid;
  v_line    stock_count_lines%rowtype;
  v_label   text;
  v_seen    boolean;
  v_code    text := btrim(coalesce(p_code, ''));
begin
  perform require_staff();
  v_count := lock_open_stock_count(p_count_id);

  if v_code = '' then
    raise exception 'Scan or type a barcode' using errcode = '22023';
  end if;
  select * into v_match from resolve_barcode(v_code) limit 1;
  v_label := trim(coalesce(v_match.brand || ' ', '') || coalesce(v_match.name, ''));

  case v_match.kind
    when 'product' then
      if v_match.is_serialized then
        raise exception '% is counted by frame; scan each frame''s own label', v_label using errcode = '22023';
      end if;
      v_line_id := ensure_stock_count_line(v_count, v_match.id);
      update stock_count_lines
         set counted_qty = coalesce(counted_qty, 0) + 1,
             counted_at = coalesce(counted_at, now()),
             counted_by = auth.uid()
       where id = v_line_id
       returning * into v_line;
      return jsonb_build_object('kind', 'product', 'product_id', v_match.id, 'label', v_label,
                                'counted_qty', v_line.counted_qty, 'in_area', v_line.in_area);
    when 'unit' then
      v_line_id := ensure_stock_count_line(v_count, v_match.product_id);
      insert into stock_count_units (stock_count_id, product_unit_id) values (v_count.id, v_match.id)
      on conflict do nothing;
      v_seen := not found;
      select * into v_line from stock_count_lines where id = v_line_id;
      return jsonb_build_object('kind', 'unit', 'unit_id', v_match.id, 'product_id', v_match.product_id,
                                'label', v_label, 'barcode', v_match.code, 'unit_status', v_match.unit_status,
                                'already_seen', v_seen, 'in_area', v_line.in_area);
    when 'racket' then
      raise exception '% is a customer''s racquet tag, not stock', v_code using errcode = '22023';
    when 'gift_card' then
      raise exception '% is a gift card, not stock', v_code using errcode = '22023';
    when 'job' then
      raise exception '% is a string job tag, not stock', v_code using errcode = '22023';
    else
      raise exception 'No product or frame has the barcode %', v_code using errcode = '22023';
  end case;
end;
$$;
revoke all on function count_stock_scan(uuid, text) from public, anon;
grant execute on function count_stock_scan(uuid, text) to authenticated;

-- 7. set_stock_count_qty ---------------------------------------------------------------------
-- A typed number replaces what's been counted, as a fresh count of the product
-- at this moment. Null clears it (not counted). Returns the new number.
create or replace function set_stock_count_qty(p_count_id uuid, p_product_id uuid, p_qty numeric)
returns numeric
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_count   stock_counts%rowtype;
  v_product products%rowtype;
  v_line_id uuid;
begin
  perform require_staff();
  v_count := lock_open_stock_count(p_count_id);

  select * into v_product from products where id = p_product_id;
  if not found then
    raise exception 'Unknown product' using errcode = '22023';
  end if;
  if v_product.is_serialized then
    raise exception '% is counted by frame; scan each frame''s own label',
      trim(coalesce(v_product.brand || ' ', '') || v_product.name) using errcode = '22023';
  end if;
  if p_qty is not null then
    perform require_half_units(p_qty, 'Quantity');
    if p_qty < 0 then
      raise exception 'A count can''t be below 0' using errcode = '22023';
    end if;
    if p_qty > 99999 then
      raise exception 'A count can be at most 99999' using errcode = '22023';
    end if;
  end if;

  v_line_id := ensure_stock_count_line(v_count, p_product_id);
  update stock_count_lines
     set counted_qty = p_qty,
         counted_at = case when p_qty is null then null else now() end,
         counted_by = case when p_qty is null then null else auth.uid() end
   where id = v_line_id;
  return p_qty;
end;
$$;
revoke all on function set_stock_count_qty(uuid, uuid, numeric) from public, anon;
grant execute on function set_stock_count_qty(uuid, uuid, numeric) to authenticated;

-- 8. set_stock_count_unit_seen -------------------------------------------------------------
-- Tick (or untick) a frame by hand, for frames without a barcode or a
-- mis-scan. Returns whether it's now seen.
create or replace function set_stock_count_unit_seen(p_count_id uuid, p_unit_id uuid, p_seen boolean)
returns boolean
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_count   stock_counts%rowtype;
  v_product uuid;
begin
  perform require_staff();
  v_count := lock_open_stock_count(p_count_id);
  if p_seen is null then
    raise exception 'Say whether the frame was seen' using errcode = '22023';
  end if;
  select product_id into v_product from product_units where id = p_unit_id;
  if not found then
    raise exception 'Unknown frame' using errcode = '22023';
  end if;

  if p_seen then
    perform ensure_stock_count_line(v_count, v_product);
    insert into stock_count_units (stock_count_id, product_unit_id) values (v_count.id, p_unit_id)
    on conflict do nothing;
  else
    delete from stock_count_units where stock_count_id = v_count.id and product_unit_id = p_unit_id;
  end if;
  return p_seen;
end;
$$;
revoke all on function set_stock_count_unit_seen(uuid, uuid, boolean) from public, anon;
grant execute on function set_stock_count_unit_seen(uuid, uuid, boolean) to authenticated;

-- 9. stock_count_frames ----------------------------------------------------------------------
-- The racquet frames a count is looking for: every in-stock frame of a racquet
-- in the count, plus any frame scanned that isn't in stock. Runs with the
-- reader's rights.
create or replace view stock_count_frames with (security_invoker = true) as
select l.stock_count_id,
       u.id          as product_unit_id,
       u.product_id,
       u.barcode,
       u.status,
       u.created_at,
       s.product_unit_id is not null as seen,
       s.seen_at
  from stock_count_lines l
  join products p on p.id = l.product_id and p.is_serialized
  join product_units u on u.product_id = l.product_id
  left join stock_count_units s on s.stock_count_id = l.stock_count_id and s.product_unit_id = u.id
 where u.status = 'in_stock' or s.product_unit_id is not null;
comment on view stock_count_frames is 'The frames a stock count is looking for, and whether each was seen (0131)';
revoke all on stock_count_frames from anon, authenticated;
grant select on stock_count_frames to authenticated;
