-- =============================================================================
-- 0147_import_trial_run.sql — the preview is a trial run of the import
-- (AceStock, 6E code review: findings 3, 4, 6, 13)
--
-- The preview used to check each row against the shop as it was before the
-- import, so two rows of one file could clash in ways only bringing them in
-- showed: the whole import then stopped, or a second balance was dropped.
--   1. import_run_rows goes through a batch once, each row seeing the ones
--      before it. The preview runs it and undoes it; posting runs it for good.
--      Both therefore say the same. A row the database refuses becomes an
--      error row instead of stopping the rest.
--   2. A second row for the same product or customer, and a code (UPC, SKU,
--      frame, racquet tag or gift card) already on an earlier row, are errors
--      naming that row: nothing is dropped without saying so.
--   3. import_batches.row_count: how many rows the file had. A batch that
--      didn't fully arrive can't be checked or posted, and rows can't be added
--      once a batch is posted or cancelled.
--   4. Customers' details (and the messages that repeat them) are cleared from
--      the import's rows once it's posted or cancelled; the customers
--      themselves are kept as usual.
-- preview_import, post_import and cancel_import are restated; import_check_row,
-- import_product_key and import_customer_key are no longer needed. Re-runnable.
-- =============================================================================

alter table import_batches add column if not exists row_count integer;
alter table import_batches drop constraint if exists ck_import_batches_row_count;
alter table import_batches add constraint ck_import_batches_row_count check (row_count is null or row_count >= 0);
comment on column import_batches.row_count is 'How many rows the file had; checked against the rows that arrived (0147)';
grant insert (row_count) on import_batches to authenticated;

-- Rows only join a batch that's still staged. Locking the batch makes a late
-- piece of a file wait for a post in progress, and then be refused.
create or replace function guard_import_rows_staged()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  perform 1 from import_batches b
    where b.id in (select distinct batch_id from added_rows)
    for share;
  if exists (select 1 from import_batches b
              where b.id in (select distinct batch_id from added_rows) and b.status <> 'staged') then
    raise exception 'This import is already posted or cancelled, so rows can''t be added to it';
  end if;
  return null;
end;
$$;
revoke all on function guard_import_rows_staged() from public, anon, authenticated;

drop trigger if exists trg_guard_import_rows_staged on import_rows;
create trigger trg_guard_import_rows_staged after insert on import_rows
  referencing new table as added_rows
  for each statement execute function guard_import_rows_staged();

-- The codes on a row, each with what to call it. UPCs, frames, racquet tags
-- and gift cards share one set, as they do at the register. Internal.
create or replace function import_row_codes(p_kind text, p_data jsonb)
returns table (code text, label text, is_product_code boolean)
language sql
immutable
set search_path = public, pg_temp
as $$
  select 'code:' || barcode_canonical(import_text(p_data -> f.field)), f.label || ' ' || import_text(p_data -> f.field), f.of_product
    from (values ('product', 'barcode', 'UPC', true), ('product', 'frame_barcode', 'Frame barcode', false),
                 ('customer', 'racquet_barcode', 'Racquet tag', false), ('customer', 'gift_card_code', 'Gift card code', false))
         f(kind, field, label, of_product)
   where f.kind = p_kind and import_text(p_data -> f.field) is not null
  union all
  select 'sku:' || import_text(p_data -> 'sku'), 'SKU ' || import_text(p_data -> 'sku'), true
   where p_kind = 'product' and import_text(p_data -> 'sku') is not null;
$$;

-- Goes through a locked batch's rows in file order, bringing each in, and
-- returns what each did, in the same order. A trial run leaves nothing
-- behind: rows that change something already in the shop are undone straight
-- away (so a register never waits on the whole file), the rest at the end.
-- Lookups always use the indexes (enable_seqscan): a new shop's tables start
-- empty, and a plan made for an empty table gets slower with every row added.
-- Internal.
create or replace function import_run_rows(p_batch import_batches, p_trial boolean,
                                            out row_nos integer[], out actions text[],
                                            out messages text[], out targets uuid[])
language plpgsql
set search_path = public, pg_temp
set enable_seqscan = off
as $$
declare
  c_undo     constant text := 'IMPUN';  -- our own code for undoing a trial
  v_batch    import_batches%rowtype := p_batch;
  v_row      import_rows%rowtype;
  v_check    record;
  v_code     record;
  v_action   text;
  v_message  text;
  v_target   uuid;
  v_pos      integer;
  v_made     boolean;
  -- Products and customers earlier rows were for, and whether the file made them.
  v_seen     uuid[] := '{}';
  v_seen_row integer[] := '{}';
  v_seen_new boolean[] := '{}';
  -- Codes earlier rows used, with the row and what it was for.
  v_codes    text[] := '{}';
  v_code_row integer[] := '{}';
  v_code_of  uuid[] := '{}';
begin
  row_nos := '{}'; actions := '{}'; messages := '{}'; targets := '{}';

  begin
    -- Only categories the shop doesn't have yet are new (and said to be).
    select coalesce(jsonb_agg(n), '[]') into v_batch.new_categories
      from jsonb_array_elements(p_batch.new_categories) n
     where not exists (select 1 from categories c where lower(c.name) = lower(btrim(n ->> 'name')));
    perform import_add_categories_and_fields(v_batch);

    for v_row in select * from import_rows where batch_id = p_batch.id order by row_no loop
      v_action := null; v_message := null; v_target := null; v_made := false;
      begin
        if v_row.kind = 'customer' then
          select * into v_check from import_check_customer(v_row.data);
        else
          select * into v_check from import_check_product(v_batch, v_row.data);
        end if;
        v_action := v_check.action; v_message := v_check.message; v_target := v_check.target_id;

        -- Already on an earlier row? Only another barcoded frame of the same
        -- racquet may be.
        v_pos := array_position(v_seen, v_target);
        if v_action <> 'error' and v_target is not null and v_pos is not null then
          if v_row.kind = 'product' and import_text(v_row.data -> 'frame_barcode') is not null then
            v_message := format('Another frame of row %s''s product', v_seen_row[v_pos]);
            v_made := v_seen_new[v_pos];
          else
            v_action := 'error';
            v_message := format('Same %s as row %s', v_row.kind, v_seen_row[v_pos]);
          end if;
        end if;
        if v_action <> 'error' then
          for v_code in select * from import_row_codes(v_row.kind, v_row.data) loop
            v_pos := array_position(v_codes, v_code.code);
            if v_pos is not null and not (v_code.is_product_code and v_code_of[v_pos] is not distinct from v_target) then
              v_action := 'error';
              v_message := format('%s is also on row %s', v_code.label, v_code_row[v_pos]);
              exit;
            end if;
          end loop;
        end if;

        if v_action in ('new', 'update') then
          v_made := v_made or v_action = 'new';
          if v_row.kind = 'customer' then
            v_target := import_post_customer(v_batch, v_row.data, v_action, v_target);
          else
            v_target := import_post_product(v_batch, v_row.data, v_action, v_target);
          end if;
          if p_trial and not v_made then
            raise exception using errcode = c_undo, message = 'undo';
          end if;
        end if;
      exception
        when others then
          if sqlstate = c_undo then
            null;  -- the trial of one row is undone; what it would do stands
          elsif left(sqlstate, 2) in ('40', '53', '55', '57') then
            raise;  -- the database is busy or stopping: not the row's fault
          else
            v_action := 'error'; v_message := sqlerrm;
          end if;
      end;

      if v_action = 'error' then
        v_target := null;
      else
        if array_position(v_seen, v_target) is null then
          v_seen := array_append(v_seen, v_target);
          v_seen_row := array_append(v_seen_row, v_row.row_no);
          v_seen_new := array_append(v_seen_new, v_made);
        end if;
        for v_code in select * from import_row_codes(v_row.kind, v_row.data) loop
          v_codes := array_append(v_codes, v_code.code);
          v_code_row := array_append(v_code_row, v_row.row_no);
          v_code_of := array_append(v_code_of, v_target);
        end loop;
      end if;
      row_nos := array_append(row_nos, v_row.row_no);
      actions := array_append(actions, v_action);
      messages := array_append(messages, v_message);
      -- What a trial makes is gone afterwards, so it's never named.
      targets := array_append(targets, case when p_trial and v_made then null else v_target end);
    end loop;

    if p_trial then
      raise exception using errcode = c_undo, message = 'undo';
    end if;
  exception
    when sqlstate 'IMPUN' then null;
  end;
end;
$$;

-- Saves what each row does and returns the totals. Internal.
create or replace function import_save_results(p_batch_id uuid, p_row_nos integer[], p_actions text[],
                                                p_messages text[], p_targets uuid[])
returns jsonb
language plpgsql
set search_path = public, pg_temp
as $$
declare
  v_summary jsonb;
begin
  update import_rows r
     set action = x.action, message = x.message, target_id = x.target_id
    from unnest(p_row_nos, p_actions, p_messages, p_targets) x(row_no, action, message, target_id)
   where r.batch_id = p_batch_id and r.row_no = x.row_no;
  select jsonb_build_object(
           'new',    count(*) filter (where a = 'new'),
           'update', count(*) filter (where a = 'update'),
           'skip',   count(*) filter (where a = 'skip'),
           'error',  count(*) filter (where a = 'error'))
    into v_summary from unnest(p_actions) a;
  update import_batches set summary = v_summary where id = p_batch_id;
  return v_summary;
end;
$$;

-- Every row of the file must have arrived. Internal.
create or replace function import_check_complete(p_batch import_batches)
returns void
language plpgsql
stable
set search_path = public, pg_temp
as $$
declare
  v_rows integer := (select count(*) from import_rows where batch_id = p_batch.id);
begin
  if p_batch.row_count is not null and v_rows <> p_batch.row_count then
    raise exception 'Only % of the file''s % rows arrived. Cancel IMP-% and check the file again',
      v_rows, p_batch.row_count, p_batch.number;
  end if;
end;
$$;

-- A finished import keeps no customer details: only what each row did. Internal.
create or replace function import_clear_customer_rows(p_batch_id uuid)
returns void
language sql
set search_path = public, pg_temp
as $$
  update import_rows set data = '{}', message = null where batch_id = p_batch_id and kind = 'customer';
$$;

create or replace function preview_import(p_batch_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_batch import_batches%rowtype := import_lock_batch(p_batch_id);
  v_run   record;
begin
  perform import_check_complete(v_batch);
  perform import_check_batch(v_batch);
  select * into v_run from import_run_rows(v_batch, true);
  return import_save_results(p_batch_id, v_run.row_nos, v_run.actions, v_run.messages, v_run.targets);
end;
$$;

comment on function preview_import(uuid) is
  'A trial run of a staged import: what each row would do (new / update / skip / error), and the totals. Changes nothing in the shop. Admins only (0147).';

create or replace function post_import(p_batch_id uuid, p_skip_errors boolean default false)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_batch   import_batches%rowtype := import_lock_batch(p_batch_id);
  v_run     record;
  v_errors  integer;
  v_summary jsonb;
begin
  perform import_check_complete(v_batch);
  perform import_check_batch(v_batch);
  select * into v_run from import_run_rows(v_batch, false);
  v_summary := import_save_results(p_batch_id, v_run.row_nos, v_run.actions, v_run.messages, v_run.targets);
  -- Rows with errors stop everything unless they're to be left out.
  v_errors := (v_summary ->> 'error')::integer;
  if v_errors > 0 and not coalesce(p_skip_errors, false) then
    raise exception '% row% of this import can''t be brought in; fix them or leave them out',
      v_errors, case when v_errors = 1 then '' else 's' end;
  end if;
  update import_batches
     set status = 'posted', posted_by = auth.uid(), posted_at = now()
   where id = p_batch_id;
  perform import_clear_customer_rows(p_batch_id);
  return v_summary;
end;
$$;

comment on function post_import(uuid, boolean) is
  'Brings a staged import into the shop in one go: new categories and fields, products with their stock and frames, and customers with their opening balances and racquets. Admins only (0143, 0144, 0147).';

create or replace function cancel_import(p_batch_id uuid)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  perform import_lock_batch(p_batch_id);
  update import_batches
     set status = 'cancelled', cancelled_by = auth.uid(), cancelled_at = now()
   where id = p_batch_id;
  perform import_clear_customer_rows(p_batch_id);
end;
$$;

drop function if exists import_check_row(import_batches, text, jsonb);
drop function if exists import_product_key(jsonb);
drop function if exists import_customer_key(jsonb);

-- Imports already finished.
update import_rows r set data = '{}', message = null
  from import_batches b
 where b.id = r.batch_id and b.status <> 'staged' and r.kind = 'customer' and r.data <> '{}';

revoke all on function import_row_codes(text, jsonb), import_run_rows(import_batches, boolean),
  import_save_results(uuid, integer[], text[], text[], uuid[]), import_check_complete(import_batches),
  import_clear_customer_rows(uuid)
  from public, anon, authenticated;
revoke all on function preview_import(uuid), post_import(uuid, boolean), cancel_import(uuid) from public, anon;
grant execute on function preview_import(uuid), post_import(uuid, boolean), cancel_import(uuid) to authenticated;
