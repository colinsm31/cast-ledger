-- =============================================================================
-- 0133_stock_count_review_fixes.sql — stock count fixes from code review
--                                     (AceStock, Phase 4D)
--
-- 1. Frames posting retires (stock_count_frames, post_stock_count):
--    - A racquet model's unseen frames are retired only when the model is in
--      the count's area and at least one of its frames was seen. Otherwise
--      they're 'uncounted' and left alone, like an uncounted product, unless
--      the admin counts the model as 0.
--    - A frame that came back into stock after the count began (a refund, a
--      demo return, a status reset) is 'new', like one received since.
--    - A frame on a held ticket is 'held' and left alone.
--    - A retired frame that's seen goes back in stock only when a stock count
--      retired it; one retired for any other reason (damaged, say) is 'check'.
--    - A posted count still lists the frames it retired.
-- 2. Blind counting: what a count expects is for admins until it's posted.
--    stock_count_review refuses staff on an open count, stock_on_hand_at is
--    no longer callable directly, and staff see only frames they've seen (and
--    frames without a barcode, which they tick by hand).
-- 3. stock_count_review also says when a product moved (sold, received…)
--    between its first and last scan (moved_during_count), so its expected
--    number may be off; and gives what an uncounted product shows now.
-- 4. post_stock_count:
--    - no longer locks the count's products, and sales lock products "for no
--      key update" (section 6), so a sale never waits for a
--      post, even with oversell blocking on;
--    - names the product when a ticked "count as 0" product was counted
--      since, or a reason is given for one that isn't counted;
--    - accepts reason keys in any case, ignores nulls in the zero list;
--    - counts a racquet with frames both retired and put back as adjusted.
-- 5. Scanning into a posted or cancelled count is refused with errcode 55000
--    (was 22023) so a register can tell and reload.
-- Re-runnable.
-- =============================================================================

-- When a line was last counted (its first is counted_at).
alter table stock_count_lines add column if not exists last_counted_at timestamptz;
update stock_count_lines set last_counted_at = counted_at where last_counted_at is null and counted_at is not null;

-- 5. A closed count refuses scans with its own errcode ----------------------------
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
      using errcode = '55000';
  end if;
  return v_count;
end;
$$;
revoke all on function lock_open_stock_count(uuid) from public, anon, authenticated;

-- Scans and typed numbers keep last_counted_at (as in 0131 otherwise).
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
             last_counted_at = now(),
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
         last_counted_at = case when p_qty is null then null else now() end,
         counted_by = case when p_qty is null then null else auth.uid() end
   where id = v_line_id;
  return p_qty;
end;
$$;
revoke all on function set_stock_count_qty(uuid, uuid, numeric) from public, anon;
grant execute on function set_stock_count_qty(uuid, uuid, numeric) to authenticated;

-- 1 and 2. Frames, with what posting does to each --------------------------------------
-- Outcomes on an open count:
--   found          seen, in stock
--   back_in_stock  seen, retired by an earlier stock count: goes back in stock
--   check          seen, but sold, a demo, on loan or retired for another reason
--   new            in stock since the count began (received, refunded, returned)
--   held           on a held ticket
--   uncounted      the model wasn't counted (no frame of it seen) or is outside
--                  the count's area: left alone
--   missing        in stock, not seen: retired when posted
-- On a posted or cancelled count: the frames seen (found, or check when not in
-- stock) and the frames the count retired (missing).
-- Staff see only the frames they've seen, and frames without a barcode, until
-- the count is posted.
create or replace view stock_count_frames with (security_invoker = true) as
select l.stock_count_id,
       u.id          as product_unit_id,
       u.product_id,
       u.barcode,
       u.status,
       u.created_at,
       s.product_unit_id is not null as seen,
       s.seen_at,
       case
         when c.status <> 'open' then
           case
             when s.product_unit_id is not null and u.status = 'in_stock' then 'found'
             when s.product_unit_id is not null then 'check'
             else 'missing'
           end
         when s.product_unit_id is not null and u.status = 'in_stock' then 'found'
         when s.product_unit_id is not null and u.status = 'retired'
              and (select h.stock_count_id from unit_status_changes h
                    where h.product_unit_id = u.id and h.to_status = 'retired'
                    order by h.changed_at desc limit 1) is not null then 'back_in_stock'
         when s.product_unit_id is not null then 'check'
         when u.created_at > c.started_at
              or exists (select 1 from unit_status_changes h
                          where h.product_unit_id = u.id and h.to_status = 'in_stock'
                            and h.changed_at > c.started_at) then 'new'
         when exists (select 1 from held_tickets t cross join lateral jsonb_array_elements(t.ticket -> 'lines') x
                       where t.expires_at > now() and x ->> 'productUnitId' = u.id::text) then 'held'
         when not l.in_area
              or not exists (select 1 from stock_count_units s2 join product_units u2 on u2.id = s2.product_unit_id
                              where s2.stock_count_id = l.stock_count_id and u2.product_id = l.product_id) then 'uncounted'
         else 'missing'
       end as outcome
  from stock_count_lines l
  join stock_counts c on c.id = l.stock_count_id
  join products p on p.id = l.product_id and p.is_serialized
  join product_units u on u.product_id = l.product_id
  left join stock_count_units s on s.stock_count_id = l.stock_count_id and s.product_unit_id = u.id
 where ((c.status = 'open' and u.status = 'in_stock')
        or s.product_unit_id is not null
        or (c.status = 'posted' and exists (select 1 from unit_status_changes h
                                             where h.product_unit_id = u.id and h.stock_count_id = c.id
                                               and h.to_status = 'retired')))
   and (c.status <> 'open' or s.product_unit_id is not null or u.barcode is null
        or auth.uid() is null or is_admin());
comment on view stock_count_frames is 'The frames a stock count is looking for, whether each was seen, and what posting does (0133)';
revoke all on stock_count_frames from anon, authenticated;
grant select on stock_count_frames to authenticated;

-- 2. Only the review (for admins) and posting work out what was on hand.
revoke execute on function stock_on_hand_at(uuid, timestamptz) from authenticated;

-- 2 and 3. Review ---------------------------------------------------------------------------
drop function if exists stock_count_review(uuid);
-- Every line of a count. For an open count, expected is worked out now (for an
-- uncounted product: what it shows now); for a posted one it's what posting
-- found. A racquet's counted number is its frames seen (in stock, or retired by
-- a count) and expected its frames in stock when the count began; a racquet
-- with no frame seen is uncounted. Admins only while the count is open.
create or replace function stock_count_review(p_count_id uuid)
returns table (
  line_id            uuid,
  product_id         uuid,
  is_serialized      boolean,
  in_area            boolean,
  counted_qty        numeric,
  counted_at         timestamptz,
  expected_qty       numeric,
  variance           numeric,
  unit_cost          numeric,
  variance_value     numeric,
  reason             text,
  moved_during_count boolean
)
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  v_status text;
begin
  perform require_staff();
  select c.status into v_status from stock_counts c where c.id = p_count_id;
  if not found then
    raise exception 'Stock count not found' using errcode = 'P0002';
  end if;
  if v_status = 'open' and auth.uid() is not null and not is_admin() then
    raise exception 'Only an admin can see what a count expects while it''s open' using errcode = '42501';
  end if;

  return query
  with lines as (
    select l.*, p.is_serialized as serialized, p.cost
      from stock_count_lines l
      join products p on p.id = l.product_id
     where l.stock_count_id = p_count_id
  ),
  frames as (
    select f.product_id,
           count(*) filter (where f.seen) as seen_n,
           count(*) filter (where f.outcome in ('found', 'back_in_stock')) as counted_n,
           count(*) filter (where f.outcome in ('found', 'missing')) as expected_n,
           count(*) filter (where f.outcome = 'uncounted') as uncounted_n
      from stock_count_frames f
     where f.stock_count_id = p_count_id
     group by f.product_id
  ),
  figures as (
    select l.id, l.product_id, l.serialized, l.in_area, l.counted_at, l.reason,
           case
             when v_status = 'posted' or not l.serialized then l.counted_qty
             when coalesce(fr.seen_n, 0) = 0 then null
             else fr.counted_n::numeric
           end as counted,
           case
             when v_status = 'posted' then l.expected_qty
             when l.serialized and coalesce(fr.seen_n, 0) = 0 then coalesce(fr.uncounted_n, 0)::numeric
             when l.serialized then fr.expected_n::numeric
             else stock_on_hand_at(l.product_id, coalesce(l.counted_at, now()))
           end as expected,
           case when v_status = 'posted' then l.unit_cost else l.cost end as cost_each,
           (not l.serialized and l.counted_at is not null and l.last_counted_at > l.counted_at
            and exists (select 1 from inventory_txns t
                         where t.product_id = l.product_id and t.stock_count_id is null
                           and t.created_at > l.counted_at and t.created_at <= l.last_counted_at)) as moved
      from lines l
      left join frames fr on fr.product_id = l.product_id
  )
  select f.id, f.product_id, f.serialized, f.in_area,
         f.counted, f.counted_at, f.expected,
         f.counted - f.expected,
         f.cost_each,
         round((f.counted - f.expected) * coalesce(f.cost_each, 0), 2),
         f.reason,
         f.moved
    from figures f;
end;
$$;
revoke all on function stock_count_review(uuid) from public, anon;
grant execute on function stock_count_review(uuid) to authenticated;

-- 1 and 4. Posting ---------------------------------------------------------------------------
-- p_zero_product_ids: uncounted products (or racquet models with no frame seen)
-- to count as 0. p_reasons: {"<product_id>": "reason", …}, every one optional.
-- Returns {"adjusted": n, "units_up": +total, "units_down": -total,
--          "frames_retired": n, "frames_back": n}.
create or replace function post_stock_count(
  p_count_id         uuid,
  p_zero_product_ids uuid[],
  p_reasons          jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_count      stock_counts%rowtype;
  v_label      text;
  v_reasons    jsonb := '{}'::jsonb;
  v_zero       uuid[];
  v_key        text;
  v_value      jsonb;
  v_product    uuid;
  v_names      text;
  v_line       record;
  v_reason     text;
  v_note       text;
  v_expected   numeric;
  v_counted    numeric;
  v_variance   numeric;
  v_txn        uuid;
  v_retire     uuid[];
  v_back       uuid[];
  v_adjusted   integer := 0;
  v_up         numeric := 0;
  v_down       numeric := 0;
  v_retired_n  integer := 0;
  v_back_n     integer := 0;
  v_rows       integer;
begin
  v_count := lock_stock_count_for_admin(p_count_id);
  v_label := 'SC-' || v_count.number;

  -- Reasons: an object of product id → text, at most 200 characters each.
  if jsonb_typeof(coalesce(p_reasons, '{}'::jsonb)) is distinct from 'object' then
    raise exception 'Reasons must be given per product' using errcode = '22023';
  end if;
  for v_key, v_value in select key, value from jsonb_each(coalesce(p_reasons, '{}'::jsonb)) loop
    if jsonb_typeof(v_value) not in ('string', 'null') then
      raise exception 'A reason must be text' using errcode = '22023';
    end if;
    if char_length(coalesce(v_value #>> '{}', '')) > 200 then
      raise exception 'Keep each reason to 200 characters' using errcode = '22023';
    end if;
    begin
      v_product := v_key::uuid;
    exception when invalid_text_representation then
      raise exception 'A reason was given for a product that isn''t in %', v_label using errcode = '22023';
    end;
    if not exists (select 1 from stock_count_lines l where l.stock_count_id = v_count.id and l.product_id = v_product) then
      raise exception 'A reason was given for a product that isn''t in %', v_label using errcode = '22023';
    end if;
    v_reasons := v_reasons || jsonb_build_object(v_product::text, v_value);
  end loop;

  -- Products to count as 0: lines of this count not counted yet (for a racquet,
  -- no frame seen). Named when one was counted since the review was loaded.
  select coalesce(array_agg(distinct z), '{}') into v_zero
    from unnest(coalesce(p_zero_product_ids, '{}')) z where z is not null;
  if exists (select 1 from unnest(v_zero) z
              where not exists (select 1 from stock_count_lines l where l.stock_count_id = v_count.id and l.product_id = z)) then
    raise exception 'Only products in % can be counted as 0', v_label using errcode = '22023';
  end if;
  select string_agg(trim(coalesce(p.brand || ' ', '') || p.name), ', ' order by p.name) into v_names
    from stock_count_lines l join products p on p.id = l.product_id
   where l.stock_count_id = v_count.id and l.product_id = any(v_zero)
     and (case when p.is_serialized
               then exists (select 1 from stock_count_units s join product_units u on u.id = s.product_unit_id
                             where s.stock_count_id = v_count.id and u.product_id = p.id)
               else l.counted_qty is not null end);
  if v_names is not null then
    raise exception '% has been counted since, so it can''t be counted as 0. Refresh the review.', v_names
      using errcode = '22023';
  end if;
  update stock_count_lines l
     set counted_qty = 0, counted_at = now(), last_counted_at = now(), counted_by = auth.uid()
    from products p
   where p.id = l.product_id and not p.is_serialized
     and l.stock_count_id = v_count.id and l.product_id = any(v_zero);

  -- A reason for a product that isn't counted (and isn't counted as 0) would be lost.
  select string_agg(trim(coalesce(p.brand || ' ', '') || p.name), ', ' order by p.name) into v_names
    from stock_count_lines l join products p on p.id = l.product_id
   where l.stock_count_id = v_count.id
     and nullif(btrim(coalesce(v_reasons ->> l.product_id::text, '')), '') is not null
     and not (l.product_id = any(v_zero))
     and (case when p.is_serialized
               then not exists (select 1 from stock_count_units s join product_units u on u.id = s.product_unit_id
                                 where s.stock_count_id = v_count.id and u.product_id = p.id)
               else l.counted_qty is null end);
  if v_names is not null then
    raise exception '% isn''t counted any more, so its reason can''t be kept. Refresh the review.', v_names
      using errcode = '22023';
  end if;

  -- Products counted by quantity. Each difference is a delta against what was
  -- on hand when the line was counted, so sales during the post don't matter
  -- and aren't held up.
  for v_line in
    select l.id, l.product_id, l.counted_qty, l.counted_at, p.cost
      from stock_count_lines l join products p on p.id = l.product_id
     where l.stock_count_id = v_count.id and not p.is_serialized and l.counted_qty is not null
     order by l.product_id
  loop
    v_reason := nullif(btrim(coalesce(v_reasons ->> v_line.product_id::text, '')), '');
    v_expected := stock_on_hand_at(v_line.product_id, v_line.counted_at);
    v_variance := v_line.counted_qty - v_expected;
    v_txn := null;
    if v_variance <> 0 then
      v_note := 'Stock count ' || v_label || coalesce(': ' || v_reason, '');
      insert into inventory_txns (txn_type, product_id, qty, note, stock_count_id)
      values ('adjust', v_line.product_id, v_variance, v_note, v_count.id)
      returning id into v_txn;
      v_adjusted := v_adjusted + 1;
      if v_variance > 0 then v_up := v_up + v_variance; else v_down := v_down + v_variance; end if;
    end if;
    update stock_count_lines
       set expected_qty = v_expected, unit_cost = v_line.cost, inventory_txn_id = v_txn, reason = v_reason
     where id = v_line.id;
  end loop;

  -- Racquets, frame by frame. Each product's frames get its reason.
  perform set_config('acestock.unit_stock_count_id', v_count.id::text, true);
  for v_line in
    select l.id, l.product_id, p.cost, l.product_id = any(v_zero) as zeroed
      from stock_count_lines l join products p on p.id = l.product_id
     where l.stock_count_id = v_count.id and p.is_serialized
     order by l.product_id
  loop
    v_reason := nullif(btrim(coalesce(v_reasons ->> v_line.product_id::text, '')), '');
    -- What the frames are before anything changes.
    select case
             when v_line.zeroed then 0
             when count(*) filter (where f.seen) = 0 then null
             else count(*) filter (where f.outcome in ('found', 'back_in_stock'))
           end,
           case
             when v_line.zeroed or count(*) filter (where f.seen) = 0 then count(*) filter (where f.outcome = 'uncounted')
             else count(*) filter (where f.outcome in ('found', 'missing'))
           end,
           coalesce(array_agg(f.product_unit_id) filter (
             where f.outcome = 'missing' or (v_line.zeroed and f.outcome = 'uncounted')), '{}'),
           coalesce(array_agg(f.product_unit_id) filter (where f.outcome = 'back_in_stock'), '{}')
      into v_counted, v_expected, v_retire, v_back
      from stock_count_frames f
     where f.stock_count_id = v_count.id and f.product_id = v_line.product_id;

    perform set_config('acestock.unit_status_reason',
                       'Not found in stock count ' || v_label || coalesce(': ' || v_reason, ''), true);
    update product_units set status = 'retired', updated_at = now()
     where id = any(v_retire) and status = 'in_stock';
    get diagnostics v_rows = row_count;
    v_retired_n := v_retired_n + v_rows;
    v_down := v_down - v_rows;
    v_variance := v_rows;

    perform set_config('acestock.unit_status_reason',
                       'Found in stock count ' || v_label || coalesce(': ' || v_reason, ''), true);
    update product_units set status = 'in_stock', updated_at = now()
     where id = any(v_back) and status = 'retired';
    get diagnostics v_rows = row_count;
    v_back_n := v_back_n + v_rows;
    v_up := v_up + v_rows;
    if v_variance + v_rows > 0 then v_adjusted := v_adjusted + 1; end if;

    update stock_count_lines
       set expected_qty = v_expected, counted_qty = v_counted,
           counted_at = case when v_counted is null then null else coalesce(counted_at, now()) end,
           last_counted_at = case when v_counted is null then null else coalesce(last_counted_at, now()) end,
           counted_by = case when v_counted is null then null else coalesce(counted_by, auth.uid()) end,
           unit_cost = v_line.cost, reason = v_reason
     where id = v_line.id;
  end loop;
  perform set_config('acestock.unit_status_reason', '', true);
  perform set_config('acestock.unit_stock_count_id', '', true);

  update stock_counts set status = 'posted', posted_at = now(), posted_by = auth.uid() where id = v_count.id;

  return jsonb_build_object('adjusted', v_adjusted, 'units_up', v_up, 'units_down', v_down,
                            'frames_retired', v_retired_n, 'frames_back', v_back_n);
end;
$$;
revoke all on function post_stock_count(uuid, uuid[], jsonb) from public, anon;
grant execute on function post_stock_count(uuid, uuid[], jsonb) to authenticated;

-- 6. Sales, adjustments and string jobs check stock under "for no key update" -----
-- With oversell blocking on, record_sale (as in 0105), adjust_stock (0049) and
-- string_job_side (0042) locked the product "for update", which also waits for
-- the key-share lock any stock movement's insert takes (a count being posted,
-- a delivery). "for no key update" still makes them wait for each other, so
-- the oversell check is just as safe, but no longer for those inserts.
-- Each is its latest version with only that lock changed.
CREATE OR REPLACE FUNCTION public.record_sale(p_lines jsonb, p_customer_id uuid, p_payments jsonb, p_note text, p_ticket jsonb DEFAULT NULL::jsonb, p_approval_id uuid DEFAULT NULL::uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_sale_id     uuid := gen_random_uuid();
  v_line        jsonb;
  v_pay         jsonb;
  v_product     uuid;
  v_unit        uuid;
  v_serialized  boolean;
  v_job         uuid;
  v_job_status  text;
  v_job_paid    uuid;
  v_gc          uuid;
  v_qty         integer;
  v_price       numeric;
  v_line_total  numeric;
  v_index       integer;
  v_totals      jsonb;
  v_taxed       boolean;
  v_priced      jsonb;
  v_list        numeric;
  v_reason      text;
  v_subtotal    numeric;
  v_total       numeric;
  v_paid        numeric := 0;
  v_method      text;
  v_amount      numeric;
  v_bal         numeric;
  v_prev        numeric;
  v_onhand      numeric;
  v_count       integer;
  v_rate        numeric;
  v_block       boolean := false;
  v_checks      boolean := false;
  v_check_no    text;
  v_tax         numeric;
  v_unit_status text;
  v_unit_prod   uuid;
  v_unit_price  numeric;
  v_line_each   numeric;
  v_ticket_each numeric;
  v_line_disc   numeric;
  v_disc_reason text;
  v_ticket      numeric := nullif(nullif(p_ticket->>'discount', '')::numeric, 0);
  v_problem     text;
  v_approved_by uuid;
  v_exempt_id   text;
  v_credit      numeric;
begin
  perform require_cents_each(p_lines, 'unit_price', 'Price');
  perform require_cents_each(p_payments, 'amount', 'Payment amount');
  if p_lines is null or jsonb_array_length(p_lines) = 0 then
    raise exception 'A sale needs at least one line';
  end if;
  if p_customer_id is not null
     and not exists (select 1 from customers where id = p_customer_id) then
    raise exception 'Unknown customer_id %', p_customer_id;
  end if;

  select block_oversell, accept_checks into v_block, v_checks from settings where id = true;

  -- Lock everything whose balance or state this sale checks, in a fixed order,
  -- so a concurrent sale waits here and then sees this sale's effects.
  if v_block then
    perform 1 from products
     where id in (select nullif(l->>'product_id', '')::uuid from jsonb_array_elements(p_lines) l)
     order by id for no key update;
  end if;
  perform 1 from product_units
   where id in (select nullif(l->>'product_unit_id', '')::uuid from jsonb_array_elements(p_lines) l)
   order by id for update;
  perform 1 from string_jobs
   where id in (select nullif(l->>'string_job_id', '')::uuid from jsonb_array_elements(p_lines) l)
   order by id for update;
  perform 1 from gift_cards
   where id in (
     select nullif(l->>'gift_card_id', '')::uuid from jsonb_array_elements(p_lines) l
     union
     select nullif(p->>'gift_card_id', '')::uuid from jsonb_array_elements(coalesce(p_payments, '[]'::jsonb)) p)
   order by id for update;
  if p_customer_id is not null and exists (
       select 1 from jsonb_array_elements(coalesce(p_payments, '[]'::jsonb)) p
       where p->>'method' = 'store_credit') then
    perform 1 from customers where id = p_customer_id for update;
  end if;
  if p_approval_id is not null then
    perform 1 from discount_approvals where id = p_approval_id for update;
  end if;
  -- Read after the locks above, like everything else this sale checks.
  v_exempt_id := customer_tax_exempt_id(p_customer_id);

  -- The totals, and which lines are taxed, come from sale_totals: the same
  -- function quote_sale uses, so the total the register showed before payment
  -- is the total this sale requires.
  v_totals   := sale_totals(p_lines, p_ticket, v_exempt_id is not null);
  v_subtotal := (v_totals->>'subtotal')::numeric;
  v_tax      := (v_totals->>'tax')::numeric;
  v_rate     := (v_totals->>'tax_rate')::numeric;
  v_total    := (v_totals->>'total')::numeric;

  insert into sales (id, customer_id, subtotal, note, ticket_discount, ticket_discount_reason, tax_exempt_id)
  values (v_sale_id, p_customer_id, 0, nullif(trim(p_note), ''),
          v_ticket, v_totals->>'ticket_discount_reason', v_exempt_id);

  for v_line, v_index in select value, ordinality - 1 from jsonb_array_elements(p_lines) with ordinality
  loop
    v_product := nullif(v_line->>'product_id', '')::uuid;
    v_unit    := nullif(v_line->>'product_unit_id', '')::uuid;
    v_job     := nullif(v_line->>'string_job_id', '')::uuid;
    v_gc      := nullif(v_line->>'gift_card_id', '')::uuid;
    v_qty     := (v_line->>'qty')::integer;
    v_price   := (v_line->>'unit_price')::numeric;
    v_priced  := v_totals->'lines'->v_index;
    v_taxed   := (v_priced->>'taxable')::boolean;
    v_list    := (v_priced->>'list_price')::numeric;
    v_reason  := v_priced->>'price_reason';
    -- The register sends the list price it showed (0105). If the catalog
    -- price has moved since, a different price would be saved as a price
    -- change nobody made: refuse, so the register shows the new price.
    if (v_line->>'list_price') is not null
       and (v_line->>'list_price')::numeric is distinct from v_list then
      raise exception 'A price changed in the catalog while this ticket was open: check the ticket and take payment again'
        using errcode = 'P0001', hint = 'price_moved';
    end if;
    v_unit_price  := (v_priced->>'unit_price')::numeric;
    v_line_each   := nullif((v_priced->>'line_discount_each')::numeric, 0);
    v_ticket_each := nullif((v_priced->>'ticket_discount_each')::numeric, 0);
    v_line_disc   := nullif(nullif(v_line->>'discount', '')::numeric, 0);
    v_disc_reason := v_priced->>'discount_reason';

    perform require_sale_line(v_line);

    v_line_total := v_qty * v_unit_price;

    if v_product is not null then
      select is_serialized into v_serialized from products where id = v_product;
      if v_serialized is null then
        raise exception 'Unknown product_id % in sale line', v_product;
      end if;

      if v_serialized then
        -- Serialized: sell one specific physical unit; no stock ledger txn.
        if v_unit is null then
          raise exception 'Product % is serialized; a product_unit_id is required', v_product;
        end if;
        if v_qty <> 1 then
          raise exception 'Serialized items sell one unit per line (qty must be 1)';
        end if;
        select status, product_id into v_unit_status, v_unit_prod
          from product_units where id = v_unit;
        if v_unit_status is null then raise exception 'Unknown product_unit_id %', v_unit; end if;
        if v_unit_prod <> v_product then raise exception 'Unit % does not belong to product %', v_unit, v_product; end if;
        if v_unit_status <> 'in_stock' then raise exception 'Unit % is not in stock (status %)', v_unit, v_unit_status; end if;

        insert into sale_lines (sale_id, product_id, product_unit_id, qty, unit_price, taxable, list_price, price_reason,
                              price_before_discount, line_discount, line_discount_each, ticket_discount_each, discount_reason)
        values (v_sale_id, v_product, v_unit, v_qty, v_unit_price, v_taxed, v_list, v_reason,
              case when v_unit_price <> v_price then v_price end, v_line_disc, v_line_each, v_ticket_each, v_disc_reason);
        update product_units
           set status = 'sold', sale_id = v_sale_id, customer_id = p_customer_id, updated_at = now()
         where id = v_unit;
      else
        -- Fungible: quantity ledger, optional oversell block.
        if v_block then
          select coalesce(sum(qty), 0) into v_onhand from inventory_txns where product_id = v_product;
          if v_onhand < v_qty then
            raise exception 'Not enough stock for product % (% on hand, % requested)', v_product, v_onhand, v_qty;
          end if;
        end if;
        insert into sale_lines (sale_id, product_id, qty, unit_price, taxable, list_price, price_reason,
                              price_before_discount, line_discount, line_discount_each, ticket_discount_each, discount_reason)
        values (v_sale_id, v_product, v_qty, v_unit_price, v_taxed, v_list, v_reason,
              case when v_unit_price <> v_price then v_price end, v_line_disc, v_line_each, v_ticket_each, v_disc_reason);
        insert into inventory_txns (txn_type, product_id, qty, sale_id) values ('sell', v_product, -v_qty, v_sale_id);
      end if;

    elsif v_job is not null then
      if v_qty <> 1 then
        raise exception 'A string job is charged once per line (qty must be 1)';
      end if;
      select status, paid_sale_id into v_job_status, v_job_paid from string_jobs where id = v_job;
      if not found then
        raise exception 'Unknown string_job_id % in sale line', v_job;
      end if;
      if v_job_status = 'cancelled' then
        raise exception 'String job % was cancelled and can''t be charged', v_job;
      end if;
      if v_job_paid = v_sale_id then
        raise exception 'String job % is on this ticket more than once', v_job;
      end if;
      if v_job_paid is not null then
        raise exception 'String job % is already paid (sale %)', v_job, v_job_paid;
      end if;
      insert into sale_lines (sale_id, string_job_id, qty, unit_price, taxable, list_price, price_reason,
                              price_before_discount, line_discount, line_discount_each, ticket_discount_each, discount_reason)
      values (v_sale_id, v_job, v_qty, v_unit_price, v_taxed, v_list, v_reason,
              case when v_unit_price <> v_price then v_price end, v_line_disc, v_line_each, v_ticket_each, v_disc_reason);
      -- The job's price becomes what was actually charged (a register discount
      -- sticks); the line keeps the job's price before the sale as its list price.
      update string_jobs set paid_sale_id = v_sale_id, price = v_unit_price where id = v_job;

    else
      if not exists (select 1 from gift_cards where id = v_gc) then
        raise exception 'Unknown gift_card_id % in sale line', v_gc;
      end if;
      select coalesce(sum(amount), 0) into v_prev from gift_card_txns where gift_card_id = v_gc;
      insert into sale_lines (sale_id, gift_card_id, qty, unit_price, taxable) values (v_sale_id, v_gc, v_qty, v_price, v_taxed);
      insert into gift_card_txns (gift_card_id, amount, reason, sale_id) values (v_gc, v_line_total, 'load', v_sale_id);
      if v_prev <= 0 then update gift_cards set customer_id = p_customer_id where id = v_gc; end if;
    end if;
  end loop;

  -- Discounts, checked after each line's own rules: anything over the staff
  -- limit needs an admin (signed in, or their approval, used up by this sale).
  v_problem := discount_approval_problem(v_totals, p_approval_id);
  if v_problem is not null then
    raise exception '%', v_problem;
  end if;
  if (v_totals->>'max_discount_percent')::numeric > (v_totals->>'staff_discount_cap')::numeric then
    if is_admin() then
      v_approved_by := auth.uid();
    else
      select approved_by into v_approved_by from discount_approvals where id = p_approval_id;
      update discount_approvals set sale_id = v_sale_id where id = p_approval_id;
    end if;
    update sales set discount_approved_by = v_approved_by where id = v_sale_id;
  end if;

  -- In an exchange (record_exchange, 0077) the returned items' credit pays
  -- first, as an 'exchange' payment; the payments cover the rest.
  v_credit := nullif(current_setting('acestock.exchange_credit', true), '')::numeric;
  if v_credit is not null and v_credit > 0 then
    if v_credit > v_total + 0.005 then
      raise exception 'The return ($%) is more than the new items ($%): give the difference back on the return',
        to_char(v_credit, 'FM999999990.00'), to_char(v_total, 'FM999999990.00');
    end if;
    insert into sale_payments (sale_id, method, amount) values (v_sale_id, 'exchange', v_credit);
    v_paid := v_credit;
  end if;

  if p_payments is not null then
    for v_pay in select * from jsonb_array_elements(p_payments)
    loop
      v_method := v_pay->>'method';
      v_amount := (v_pay->>'amount')::numeric;
      v_gc     := nullif(v_pay->>'gift_card_id', '')::uuid;

      if v_amount is null or v_amount <= 0 then raise exception 'Payment amount must be positive'; end if;
      if v_method not in ('cash', 'credit', 'gift_card', 'store_credit', 'check') then raise exception 'Invalid payment method "%"', v_method; end if;

      if v_method = 'gift_card' then
        if v_gc is null then raise exception 'Gift card payment needs a gift_card_id'; end if;
        select coalesce(sum(amount), 0) into v_bal from gift_card_txns where gift_card_id = v_gc;
        if v_bal < v_amount then raise exception 'Gift card balance % is less than %', v_bal, v_amount; end if;
        insert into gift_card_txns (gift_card_id, amount, reason, sale_id) values (v_gc, -v_amount, 'redeem', v_sale_id);
        insert into sale_payments (sale_id, method, amount, gift_card_id) values (v_sale_id, 'gift_card', v_amount, v_gc);
        select coalesce(sum(amount), 0) into v_bal from gift_card_txns where gift_card_id = v_gc;
        if v_bal <= 0 then update gift_cards set customer_id = null where id = v_gc; end if;
      elsif v_method = 'check' then
        if not coalesce(v_checks, false) then
          raise exception 'This shop doesn''t take checks: turn them on in Settings first';
        end if;
        v_check_no := require_check_number(v_pay->>'check_number');
        insert into sale_payments (sale_id, method, amount, check_number) values (v_sale_id, 'check', v_amount, v_check_no);
      elsif v_method = 'store_credit' then
        if p_customer_id is null then raise exception 'Store credit needs a customer on the sale'; end if;
        select coalesce(sum(amount), 0) into v_bal from store_credit_txns where customer_id = p_customer_id;
        if v_bal < v_amount then raise exception 'Store credit balance % is less than %', v_bal, v_amount; end if;
        insert into store_credit_txns (customer_id, amount, reason, sale_id) values (p_customer_id, -v_amount, 'redeem', v_sale_id);
        insert into sale_payments (sale_id, method, amount) values (v_sale_id, 'store_credit', v_amount);
      else
        insert into sale_payments (sale_id, method, amount) values (v_sale_id, v_method, v_amount);
      end if;

      v_paid := v_paid + v_amount;
    end loop;
  end if;

  if abs(v_paid - v_total) > 0.005 then
    raise exception 'Payments ($%) must equal the sale total ($%). The total may have changed: go back and check the ticket.',
      to_char(v_paid, 'FM999999990.00'), to_char(v_total, 'FM999999990.00');
  end if;

  select count(*) into v_count from sale_payments where sale_id = v_sale_id;
  update sales
     set subtotal = v_subtotal,
         tax = v_tax,
         tax_rate = v_rate,
         payment_method = case
           when v_count = 0 then null
           when v_count = 1 then (select method from sale_payments where sale_id = v_sale_id limit 1)
           else 'split'
         end
   where id = v_sale_id;

  return v_sale_id;
end;
$function$;

CREATE OR REPLACE FUNCTION public.adjust_stock(p_product_id uuid, p_qty numeric, p_note text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_id         uuid := gen_random_uuid();
  v_serialized boolean;
  v_name       text;
  v_on_hand    numeric;
begin
  perform require_half_units(p_qty, 'Quantity');
  if p_qty is null or p_qty = 0 then
    raise exception 'Adjustment quantity must be non-zero';
  end if;
  -- Lock the product, so a sale of the same item waits (and vice versa).
  select is_serialized, trim(coalesce(brand || ' ', '') || name) into v_serialized, v_name
    from products where id = p_product_id
    for no key update;
  if not found then
    raise exception 'Unknown product_id %', p_product_id;
  end if;
  if v_serialized then
    raise exception '% is tracked by unit; its stock is the units in stock, not an adjustable count', v_name;
  end if;

  if p_qty < 0 and coalesce((select block_oversell from settings where id), false) then
    select coalesce(sum(qty), 0) into v_on_hand from inventory_txns where product_id = p_product_id;
    if v_on_hand + p_qty < 0 then
      raise exception 'Only % of % on hand; this would take it to %',
        trim_scale(v_on_hand), v_name, trim_scale(v_on_hand + p_qty);
    end if;
  end if;

  insert into inventory_txns (id, txn_type, product_id, qty, note)
  values (v_id, 'adjust', p_product_id, p_qty, nullif(trim(p_note),''));
  return v_id;
end;
$function$;

CREATE OR REPLACE FUNCTION public.string_job_side(p_product_id uuid, p_job_id uuid, p_check_available boolean, p_side text)
 RETURNS TABLE(brand text, name text, specs jsonb)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_product   products%rowtype;
  v_category  text;
  v_label     text;
  v_missing   text;
  v_on_hand   numeric;
  v_committed integer;
begin
  perform require_staff();

  select p.* into v_product from products p where p.id = p_product_id for no key update;
  if not found then
    raise exception 'Unknown string %', p_product_id;
  end if;
  select c.name into v_category from categories c where c.id = v_product.category_id;
  v_label := trim(coalesce(v_product.brand || ' ', '') || v_product.name);

  if v_category is distinct from 'Strings' then
    raise exception 'The % (%) isn''t a string', p_side, v_label;
  end if;
  if not v_product.is_active then
    raise exception '% is no longer active, so it can''t be used for a string job', v_label;
  end if;

  -- Every string attribute (color, gauge, …) must be set on the catalog string.
  select string_agg(a.name, ', ' order by a.sort_order) into v_missing
    from attribute_defs a
    join categories c on c.id = a.category_id and c.name = 'Strings'
   where coalesce(v_product.attributes->>a.name, '') = '';
  if v_missing is not null then
    raise exception '% has no % set in the catalog', v_label, v_missing;
  end if;

  select coalesce(jsonb_object_agg(a.name, v_product.attributes->a.name), '{}'::jsonb) into specs
    from attribute_defs a
    join categories c on c.id = a.category_id and c.name = 'Strings';

  if p_check_available and coalesce((select block_oversell from settings where id), false) then
    select coalesce(sum(t.qty), 0) into v_on_hand from inventory_txns t where t.product_id = p_product_id;
    select count(*) into v_committed
      from string_jobs j
     where j.status = 'entered'
       and j.id is distinct from p_job_id
       and (j.main_product_id = p_product_id or j.cross_product_id = p_product_id);
    if v_on_hand - v_committed < 1 then
      raise exception '% (%) has none available', v_label,
        (select string_agg(value, ' ' order by key) from jsonb_each_text(specs));
    end if;
  end if;

  brand := v_product.brand;
  name  := v_product.name;
  return next;
end;
$function$;
