-- =============================================================================
-- 0135_job_status_links.sql — a link where the customer sees their job
-- (AceStock, Phase 6B)
--
-- Before:
--   • The ready message said the racquet was ready, and nothing more. A
--     customer who wanted the setup or what they owe phoned the shop.
--
-- Now:
--   1. Each string job has a status_token: 128 random bits, URL-safe, unique.
--      Staff read it (to copy the link); only new_job_status_link changes it.
--   2. Settings hold the shop's web address (status_link_base_url; empty =
--      links off) and how many days a link keeps working after the job is
--      picked up or cancelled (status_link_days, default 30). The link is
--      <address>/status/<token>.
--   3. The ready templates get {status_link}. While links are off, a line
--      that has {status_link} is left out of the message, so no half-sentence
--      is sent. The default templates gain a "Job status" line; templates an
--      admin already changed are left alone.
--   4. job_status_for_link(token) — what the customer's page shows: first
--      name, job number, racquet, where the job stands, promised time, the
--      setup, price and balance due, and the shop's name and address. Nothing
--      else about the customer. Service role only: the job-status Edge Function
--      calls it, so signed-out visitors still can't call any owner-rights
--      function (test 13). An unknown, expired or switched-off link answers
--      null, all the same.
--   5. new_job_status_link(job) — staff replace a job's link (one forwarded by
--      mistake); the old link stops working.
--
-- Re-runnable.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 1. The token
-- -----------------------------------------------------------------------------
-- 16 random bytes as unpadded base64url: 22 characters.
create or replace function new_status_token()
returns text
language sql
volatile
set search_path = public, pg_temp
as $$
  select translate(rtrim(encode(extensions.gen_random_bytes(16), 'base64'), '='), '+/', '-_')
$$;
-- Staff run it as the column default when they add a job.
revoke all on function new_status_token() from public, anon;
grant execute on function new_status_token() to authenticated;

alter table string_jobs add column if not exists status_token text;
update string_jobs set status_token = new_status_token() where status_token is null;
alter table string_jobs alter column status_token set default new_status_token();
alter table string_jobs alter column status_token set not null;
create unique index if not exists string_jobs_status_token_key on string_jobs (status_token);
comment on column string_jobs.status_token is
  'Secret in the customer''s job status link (/status/<token>); replaced by new_job_status_link';

-- -----------------------------------------------------------------------------
-- 2. Settings
-- -----------------------------------------------------------------------------
alter table settings add column if not exists status_link_base_url text;
alter table settings add column if not exists status_link_days integer not null default 30;

alter table settings drop constraint if exists ck_settings_status_link;
alter table settings add constraint ck_settings_status_link check (
  (status_link_base_url is null
   or (status_link_base_url ~ '^https?://[^\s/?#]+(/[^\s?#]*)?$'
       and char_length(status_link_base_url) <= 200))
  and status_link_days between 1 and 365
);
comment on column settings.status_link_base_url is
  'The shop''s web address for customer job links, e.g. https://shop.example.com; empty = links off';
comment on column settings.status_link_days is
  'Days a customer job link keeps working after pickup or cancel';

grant update (status_link_base_url, status_link_days) on settings to authenticated;

-- The link for one job, or null while links are off.
create or replace function job_status_link(p_token text)
returns text
language sql
stable
set search_path = public, pg_temp
as $$
  select rtrim(s.status_link_base_url, '/') || '/status/' || p_token
    from settings s
   where s.id and nullif(btrim(s.status_link_base_url), '') is not null
$$;
revoke all on function job_status_link(text) from public, anon;
grant execute on function job_status_link(text) to authenticated;

-- -----------------------------------------------------------------------------
-- 3. Templates
-- -----------------------------------------------------------------------------
-- Defaults with the new line; a template still on the old default moves to
-- the new one.
alter table settings alter column ready_email_body set default
  E'Hi {first_name},\n\nYour {racquet} is strung and ready to pick up (job {job_number}).\nJob status: {status_link}\n\nThanks,\n{shop_name}';
alter table settings alter column ready_sms_body set default
  E'Hi {first_name}, your {racquet} is strung and ready at {shop_name} (job {job_number}).\nJob status: {status_link}\nReply STOP to opt out.';

update settings
   set ready_email_body = E'Hi {first_name},\n\nYour {racquet} is strung and ready to pick up (job {job_number}).\nJob status: {status_link}\n\nThanks,\n{shop_name}'
 where ready_email_body = E'Hi {first_name},\n\nYour {racquet} is strung and ready to pick up (job {job_number}).\n\nThanks,\n{shop_name}';
update settings
   set ready_sms_body = E'Hi {first_name}, your {racquet} is strung and ready at {shop_name} (job {job_number}).\nJob status: {status_link}\nReply STOP to opt out.'
 where ready_sms_body = 'Hi {first_name}, your {racquet} is strung and ready at {shop_name} (job {job_number}). Reply STOP to opt out.';

-- A template ready to fill: while there's no link, lines with {status_link}
-- are taken out.
create or replace function ready_template(p_template text, p_link text)
returns text
language sql
immutable
set search_path = public, pg_temp
as $$
  select case
    when nullif(p_link, '') is not null then coalesce(p_template, '')
    else regexp_replace(coalesce(p_template, ''), '[^\n]*\{status_link\}[^\n]*(\n|$)', '', 'g')
  end
$$;
grant execute on function ready_template(text, text) to authenticated;

-- As 0086, plus status_link (empty while links are off).
create or replace function job_ready_values(p_job_id uuid)
returns jsonb
language sql
stable
set search_path = public, pg_temp
as $$
  select jsonb_build_object(
           'first_name',  c.first_name,
           'last_name',   c.last_name,
           'job_number',  'J' || j.job_number,
           'racquet',     coalesce(nullif(btrim(concat_ws(' ', r.brand, r.model)), ''), 'racquet'),
           'shop_name',   coalesce(nullif(btrim(s.shop_name), ''), 'the shop'),
           'status_link', coalesce(job_status_link(j.status_token), ''))
    from string_jobs j
    join customer_rackets r on r.id = j.customer_racket_id
    join customers c on c.id = r.customer_id
    cross join settings s
   where j.id = p_job_id
$$;
revoke all on function job_ready_values(uuid) from public, anon;
grant execute on function job_ready_values(uuid) to authenticated;

-- As 0086, with each template passed through ready_template first.
create or replace function queue_job_ready()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_customer customers%rowtype;
  v_values   jsonb;
  v_settings settings%rowtype;
  v_link     text;
begin
  if new.status <> 'complete' or old.status = 'complete' then
    return null;
  end if;
  select c.* into v_customer
    from customer_rackets r join customers c on c.id = r.customer_id
   where r.id = new.customer_racket_id;
  if not found or not v_customer.is_active then
    return null;
  end if;
  select * into v_settings from settings where id;
  v_values := job_ready_values(new.id);
  v_link := v_values->>'status_link';

  if v_customer.email_opt_in and is_valid_email(v_customer.email) then
    insert into notifications (kind, channel, customer_id, string_job_id, to_address, subject, body)
    values ('job_ready', 'email', v_customer.id, new.id, btrim(v_customer.email),
            render_template(ready_template(v_settings.ready_email_subject, v_link), v_values),
            render_template(ready_template(v_settings.ready_email_body, v_link), v_values));
  end if;
  if v_customer.sms_opt_in and phone_e164(v_customer.phone_number) is not null then
    insert into notifications (kind, channel, customer_id, string_job_id, to_address, body)
    values ('job_ready', 'sms', v_customer.id, new.id, phone_e164(v_customer.phone_number),
            render_template(ready_template(v_settings.ready_sms_body, v_link), v_values));
  end if;
  return null;
end;
$$;
revoke all on function queue_job_ready() from public, anon, authenticated;

-- -----------------------------------------------------------------------------
-- 4. What the customer's page shows (service role only)
-- -----------------------------------------------------------------------------
create or replace function job_status_for_link(p_token text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  v_job      string_jobs%rowtype;
  v_customer customers%rowtype;
  v_racket   customer_rackets%rowtype;
  v_settings settings%rowtype;
  v_closed   timestamptz;
  v_open     boolean;
begin
  if p_token is null or p_token !~ '^[A-Za-z0-9_-]{22}$' then
    return null;
  end if;
  select * into v_settings from settings where id;
  if nullif(btrim(v_settings.status_link_base_url), '') is null then
    return null;
  end if;
  select * into v_job from string_jobs where status_token = p_token;
  if not found then
    return null;
  end if;
  v_closed := case v_job.status
                when 'delivered' then v_job.delivered_at
                when 'cancelled' then coalesce(v_job.cancelled_at, v_job.refunded_at, v_job.updated_at)
              end;
  if v_closed is not null and v_closed < now() - make_interval(days => v_settings.status_link_days) then
    return null;
  end if;
  select * into v_racket from customer_rackets where id = v_job.customer_racket_id;
  select * into v_customer from customers where id = v_racket.customer_id;
  v_open := v_job.status <> 'cancelled' and v_job.paid_sale_id is null;

  return jsonb_build_object(
    'shop_name',     coalesce(nullif(btrim(v_settings.shop_name), ''), 'the shop'),
    'shop_address',  nullif(btrim(v_settings.shop_address), ''),
    'time_zone',     v_settings.time_zone,
    'job_number',    'J' || v_job.job_number,
    'first_name',    v_customer.first_name,
    'racquet',       coalesce(nullif(btrim(concat_ws(' ', v_racket.brand, v_racket.model)), ''), 'Racquet'),
    'status',        v_job.status,
    'is_rush',       v_job.is_rush,
    'promised_at',   v_job.promised_at,
    'entered_at',    v_job.entered_at,
    'completed_at',  v_job.completed_at,
    'delivered_at',  v_job.delivered_at,
    'mains',         jsonb_build_object(
                       'string',            nullif(btrim(concat_ws(' ', v_job.main_brand, v_job.main_string)), ''),
                       'tension',           v_job.main_tension,
                       'customer_supplied', v_job.main_customer_supplied),
    'crosses',       jsonb_build_object(
                       'string',            nullif(btrim(concat_ws(' ', v_job.cross_brand, v_job.cross_string)), ''),
                       'tension',           v_job.cross_tension,
                       'customer_supplied', v_job.cross_customer_supplied),
    'price',         v_job.price,
    'paid',          v_job.paid_sale_id is not null,
    'refunded',      v_job.refunded_at is not null,
    'balance_due',   case when v_open then coalesce(v_job.price, 0) else 0 end,
    'plus_tax',      v_open and coalesce(v_job.price, 0) > 0 and coalesce(v_settings.tax_stringing, false)
                       and v_settings.tax_rate > 0 and not coalesce(v_customer.tax_exempt, false));
end;
$$;
revoke all on function job_status_for_link(text) from public, anon, authenticated;
grant execute on function job_status_for_link(text) to service_role;

-- -----------------------------------------------------------------------------
-- 5. Replacing a link
-- -----------------------------------------------------------------------------
create or replace function new_job_status_link(p_job_id uuid)
returns text
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_token text := new_status_token();
begin
  perform require_staff();
  update string_jobs set status_token = v_token where id = p_job_id;
  if not found then
    raise exception 'This string job is no longer on file';
  end if;
  return v_token;
end;
$$;
revoke all on function new_job_status_link(uuid) from public, anon;
grant execute on function new_job_status_link(uuid) to authenticated;
