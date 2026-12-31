-- =============================================================================
-- 0169_run_once.sql — refunds, stock and credit sent twice are saved once
-- (AceStock, Phase 6F follow-up)
--
-- Before: 0167 protected sales only. A browser sends a request again by itself
-- when the connection drops before the reply, and staff press the button again
-- after an error, so a partial refund, a delivery or a cash paid-out could be
-- saved twice.
--
--   1. saved_requests: what each request saved, by the id the app gave it.
--   2. run_once: runs one of the actions below under that id. The same id with
--      the same contents returns the first answer without running again; with
--      other contents it's refused. A refused action saves nothing, so its id
--      can be used again.
--
-- The actions themselves are unchanged and can still be called directly, so an
-- app still running the earlier version isn't affected.
--
-- Not covered, because a repeat is already refused or changes nothing: opening
-- and closing drawers, starting and posting counts, demos, sending, cancelling
-- and finishing transfers, statuses.
--
-- Re-runnable.
-- =============================================================================

-- 1. What was saved -------------------------------------------------------------------------
create table if not exists saved_requests (
  id           uuid primary key,
  action       text not null,
  request_hash text not null,
  result       jsonb,
  created_at   timestamptz not null default now()
);
comment on table saved_requests is
  'Requests run_once has saved, so a repeat gets the first answer; kept 7 days (0169)';
create index if not exists idx_saved_requests_created_at on saved_requests (created_at);
-- Only run_once reads or writes it.
alter table saved_requests enable row level security;
revoke all on saved_requests from public, anon, authenticated;
drop trigger if exists trg_enforce_staff_writer on saved_requests;
create trigger trg_enforce_staff_writer before insert or update or delete on saved_requests
  for each statement execute function enforce_staff_writer();

-- 2. run_once --------------------------------------------------------------------------------
create or replace function run_once(p_request_id uuid, p_action text, p_args jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  -- Each checks for itself who may use it, as when it's called directly.
  c_actions constant text[] := array[
    'record_refund', 'record_exchange', 'change_paid_string_job',
    'receive_stock', 'adjust_stock', 'receive_units', 'receive_purchase_order', 'receive_stock_transfer',
    'count_stock_scan',
    'save_purchase_order', 'save_stock_transfer', 'hold_ticket',
    'add_store_credit', 'adjust_gift_card', 'record_drawer_movement'];
  v_hash    text;
  v_saved   saved_requests%rowtype;
  v_names   text[];
  v_types   text[];
  v_unknown text;
  v_values  text;
  v_columns text;
  v_result  jsonb;
begin
  perform require_staff();
  if p_request_id is null then
    raise exception 'The request needs an id' using errcode = '22023';
  end if;
  if p_action is null or not (p_action = any(c_actions)) then
    raise exception 'Unknown action %', p_action using errcode = '22023';
  end if;
  if p_args is null or jsonb_typeof(p_args) <> 'object' then
    raise exception 'The request needs its details' using errcode = '22023';
  end if;

  -- The store counts as part of the request: the same entry at another store is another entry.
  v_hash := encode(sha256(convert_to(jsonb_build_array(
    p_action, p_args, nullif(current_setting('request.headers', true), '')::json ->> 'x-acestock-location')::text, 'UTF8')), 'hex');
  -- Sent twice at once: the second waits for the first.
  perform pg_advisory_xact_lock(hashtextextended('acestock.request:' || p_request_id::text, 0));
  select * into v_saved from saved_requests where id = p_request_id;
  if found then
    if v_saved.request_hash = v_hash then
      return jsonb_build_object('id', p_request_id, 'result', v_saved.result);
    end if;
    raise exception 'Your last try did save, and this one is different. Reload the page and check what was saved before entering more'
      using errcode = 'P0001', hint = 'request_already_saved';
  end if;

  -- Called by name with the details given, read the way the API reads them.
  select p.proargnames, array(select format_type(t.type_id, null)
                                from unnest(p.proargtypes::oid[]) with ordinality t (type_id, position) order by t.position)
    into strict v_names, v_types
    from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = p_action;
  select string_agg(k, ', ') into v_unknown from jsonb_object_keys(p_args) k where k <> all(v_names);
  if v_unknown is not null then
    raise exception 'Unknown details for %: %', p_action, v_unknown using errcode = '22023';
  end if;
  select string_agg(format('%1$I => a.%1$I', arg.name), ', '), string_agg(format('%I %s', arg.name, arg.type), ', ')
    into v_values, v_columns
    from unnest(v_names, v_types) arg (name, type)
   where p_args ? arg.name;
  execute format('select to_jsonb(public.%I(%s)) from jsonb_to_record($1) as a(%s)', p_action, v_values, v_columns)
    into v_result using p_args;

  insert into saved_requests (id, action, request_hash, result) values (p_request_id, p_action, v_hash, v_result);
  -- Repeats come within minutes; a few old rows go each time.
  delete from saved_requests where id in (
    select id from saved_requests where created_at < now() - interval '7 days'
     order by created_at limit 20 for update skip locked);
  return jsonb_build_object('id', p_request_id, 'result', v_result);
end;
$$;
revoke all on function run_once(uuid, text, jsonb) from public, anon;
grant execute on function run_once(uuid, text, jsonb) to authenticated;
