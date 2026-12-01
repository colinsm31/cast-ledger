-- The customer's job status link (0135).
begin;
\ir helpers/setup.psql

select plan(36);

update settings set shop_name = 'Ace Racquets', shop_address = '1 Court Rd' where id;
insert into customers (id, first_name, last_name, email, phone_number, email_opt_in, sms_opt_in) values
  ('00000000-0000-0000-0000-000000000c61', 'Sam', 'Private', 'sam@example.com', '(415)555-0123', true, true);
insert into customer_rackets (id, customer_id, brand, model) values
  ('00000000-0000-0000-0000-000000000f61', '00000000-0000-0000-0000-000000000c61', 'Wilson', 'Blade 98'),
  ('00000000-0000-0000-0000-000000000f62', '00000000-0000-0000-0000-000000000c61', 'Head', 'Speed');
insert into string_jobs (id, customer_racket_id, main_product_id, cross_product_id, main_brand, main_string,
                         cross_brand, cross_string, main_tension, cross_tension, price, strung_by) values
  ('00000000-0000-0000-0000-000000000961', '00000000-0000-0000-0000-000000000f61',
   '00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000b1',
   'TestBrand', 'Test String 16', 'TestBrand', 'Test String 16', 52, 50, 35, 'Pat'),
  ('00000000-0000-0000-0000-000000000962', '00000000-0000-0000-0000-000000000f62',
   '00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000b1',
   'TestBrand', 'Test String 16', 'TestBrand', 'Test String 16', 52, 52, 35, 'Pat');

create temp table t_tokens as
  select id, status_token from string_jobs
   where id in ('00000000-0000-0000-0000-000000000961', '00000000-0000-0000-0000-000000000962');
grant select on t_tokens to authenticated, anon, service_role;

-- ---------------------------------------------------------------------------
-- The token
-- ---------------------------------------------------------------------------
select ok((select bool_and(status_token ~ '^[A-Za-z0-9_-]{22}$') from t_tokens), 'each job gets a 22-character URL-safe token');
select is((select count(distinct status_token)::int from t_tokens), 2, 'tokens differ from job to job');
select is((select count(*)::int from string_jobs where status_token is null), 0, 'no job is without one');

-- ---------------------------------------------------------------------------
-- Settings
-- ---------------------------------------------------------------------------
select is(job_status_link('abc'), null, 'no link while the shop''s web address isn''t set');
select throws_like($$ update settings set status_link_base_url = 'ftp://shop.example.com' where id $$,
                   '%ck_settings_status_link%', 'the address must be a web address');
select throws_like($$ update settings set status_link_base_url = 'https://shop example.com' where id $$,
                   '%ck_settings_status_link%', 'with no spaces');
select throws_like($$ update settings set status_link_base_url = 'https://shop.example.com/?x=1' where id $$,
                   '%ck_settings_status_link%', 'and no query');
select throws_like($$ update settings set status_link_days = 0 where id $$,
                   '%ck_settings_status_link%', 'a link lasts at least a day');
select throws_like($$ update settings set status_link_days = 366 where id $$,
                   '%ck_settings_status_link%', 'and at most a year');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
update settings set status_link_base_url = 'https://shop.example.com' where id;
select is((select status_link_base_url from settings where id), null, 'staff can''t set the address');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select lives_ok($$ update settings set status_link_base_url = 'https://shop.example.com/', status_link_days = 30 where id $$,
                'an admin can');
select is(job_status_link('abc'), 'https://shop.example.com/status/abc', 'the link is <address>/status/<token>');
select tests.clear_authentication();

-- ---------------------------------------------------------------------------
-- Templates
-- ---------------------------------------------------------------------------
select ok((select ready_email_body like '%Job status: {status_link}%' and ready_sms_body like '%Job status: {status_link}%'
             from settings where id), 'the default templates have a job status line');
select is(ready_template(E'Hi\nJob status: {status_link}\nBye', ''), E'Hi\nBye', 'without a link, its line is left out');
select is(ready_template('Hi. See {status_link}', null), 'Hi. See', 'a one-line template keeps its words, without the link (0139)');
select is(ready_template(E'Hi\nSee {status_link}', 'x'), E'Hi\nSee {status_link}', 'with a link, the template is kept');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select advance_string_job('00000000-0000-0000-0000-000000000961', 'complete');
select ok((select body from notifications where string_job_id = '00000000-0000-0000-0000-000000000961' and channel = 'sms')
          like E'%(job J%).\nJob status: https://shop.example.com/status/' || (select status_token from t_tokens where id = '00000000-0000-0000-0000-000000000961') || E'\nReply STOP to opt out.',
          'the ready text carries the job''s link');
select ok((select body from notifications where string_job_id = '00000000-0000-0000-0000-000000000961' and channel = 'email')
          like '%Job status: https://shop.example.com/status/%', 'so does the email');
select tests.clear_authentication();

update settings set status_link_base_url = null where id;
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select advance_string_job('00000000-0000-0000-0000-000000000962', 'complete');
select ok((select body from notifications where string_job_id = '00000000-0000-0000-0000-000000000962' and channel = 'sms')
          not like '%Job status%', 'with links off, the text leaves the line out');
select tests.clear_authentication();
update settings set status_link_base_url = 'https://shop.example.com' where id;

-- ---------------------------------------------------------------------------
-- What the customer's page shows
-- ---------------------------------------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select throws_like($$ select job_status_for_link((select status_token from t_tokens limit 1)) $$,
                   '%permission denied%', 'staff can''t call the page''s lookup');
select tests.act_as_anon();
select throws_like($$ select job_status_for_link((select status_token from t_tokens limit 1)) $$,
                   '%permission denied%', 'nor can signed-out visitors');
select tests.clear_authentication();

set local role service_role;
select is(
  job_status_for_link((select status_token from t_tokens where id = '00000000-0000-0000-0000-000000000961'))
    - 'promised_at' - 'entered_at' - 'completed_at' - 'time_zone' - 'price' - 'balance_due',
  jsonb_build_object(
    'shop_name', 'Ace Racquets', 'shop_address', '1 Court Rd',
    'job_number', 'J' || (select job_number from string_jobs where id = '00000000-0000-0000-0000-000000000961'),
    'first_name', 'Sam', 'racquet', 'Wilson Blade 98', 'status', 'complete', 'is_rush', false,
    'delivered_at', null,
    'mains',   jsonb_build_object('string', 'TestBrand Test String 16', 'tension', 52, 'customer_supplied', false),
    'crosses', jsonb_build_object('string', 'TestBrand Test String 16', 'tension', 50, 'customer_supplied', false),
    'paid', false, 'refunded', false, 'plus_tax', false),
  'the job, its setup and the shop: no last name, phone or email');
select is((job_status_for_link((select status_token from t_tokens where id = '00000000-0000-0000-0000-000000000961'))->>'balance_due')::numeric,
          35::numeric, 'an unpaid job owes its price');
select is(job_status_for_link('short'), null, 'a malformed token answers nothing');
select is(job_status_for_link('AAAAAAAAAAAAAAAAAAAAAA'), null, 'nor does an unknown one');
reset role;

update settings set tax_stringing = true where id;
update string_jobs set price = 30 where id = '00000000-0000-0000-0000-000000000961';
set local role service_role;
select is((job_status_for_link((select status_token from t_tokens where id = '00000000-0000-0000-0000-000000000961'))->>'plus_tax')::boolean,
          true, 'tax is mentioned when the shop taxes stringing');
reset role;
update customers set tax_exempt = true, tax_exempt_id = 'EX-1' where id = '00000000-0000-0000-0000-000000000c61';
set local role service_role;
select is((job_status_for_link((select status_token from t_tokens where id = '00000000-0000-0000-0000-000000000961'))->>'plus_tax')::boolean,
          false, 'but not for a tax-exempt customer');
reset role;

update string_jobs set status = 'cancelled', cancelled_at = now() where id = '00000000-0000-0000-0000-000000000962';
set local role service_role;
select is((job_status_for_link((select status_token from t_tokens where id = '00000000-0000-0000-0000-000000000962'))->>'balance_due')::numeric,
          0::numeric, 'a cancelled job owes nothing');
reset role;

update string_jobs set status = 'delivered', delivered_at = now() - interval '29 days'
 where id = '00000000-0000-0000-0000-000000000961';
set local role service_role;
select isnt(job_status_for_link((select status_token from t_tokens where id = '00000000-0000-0000-0000-000000000961')),
            null, 'the link still works 29 days after pickup');
reset role;
update string_jobs set delivered_at = now() - interval '31 days' where id = '00000000-0000-0000-0000-000000000961';
set local role service_role;
select is(job_status_for_link((select status_token from t_tokens where id = '00000000-0000-0000-0000-000000000961')),
          null, 'and stops after 30');
reset role;

update string_jobs set delivered_at = now() where id = '00000000-0000-0000-0000-000000000961';
update settings set status_link_base_url = null where id;
set local role service_role;
select is(job_status_for_link((select status_token from t_tokens where id = '00000000-0000-0000-0000-000000000961')),
          null, 'links switched off answer nothing');
reset role;
update settings set status_link_base_url = 'https://shop.example.com' where id;

-- ---------------------------------------------------------------------------
-- Replacing a link
-- ---------------------------------------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select throws_like($$ update string_jobs set status_token = 'x' where id = '00000000-0000-0000-0000-000000000961' $$,
                   '%permission denied%', 'staff can''t set a token by hand');
create temp table t_new as select new_job_status_link('00000000-0000-0000-0000-000000000961') as token;
select tests.clear_authentication();
select is((select status_token from string_jobs where id = '00000000-0000-0000-0000-000000000961'),
          (select token from t_new), 'new_job_status_link gives the job a new token');
set local role service_role;
select is(job_status_for_link((select status_token from t_tokens where id = '00000000-0000-0000-0000-000000000961')),
          null, 'the old link stops working');
reset role;

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select throws_like($$ select new_job_status_link('00000000-0000-0000-0000-000000000999') $$,
                   'This string job is no longer on file', 'an unknown job');
select tests.act_as_anon();
select throws_like($$ select new_job_status_link('00000000-0000-0000-0000-000000000961') $$,
                   '%permission denied%', 'signed-out visitors can''t replace a link');

select * from finish();
rollback;
