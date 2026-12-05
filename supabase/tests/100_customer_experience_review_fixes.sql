-- Phase 6B code review fixes (0139).
begin;
\ir helpers/setup.psql

select plan(25);

update settings set staff_discount_cap = 0, stringing_labor = 20, shop_name = 'Ace Racquets',
                    status_link_base_url = 'https://shop.example.com' where id;
select tests.create_staff('00000000-0000-0000-0000-0000000001a3', 'pending6b@test.local', 'pending');

insert into customers (id, first_name, last_name, email, phone_number, email_opt_in, sms_opt_in) values
  ('00000000-0000-0000-0000-000000001c01', 'Team', 'Player', 'team@example.com', '(415)555-0199', true, true),
  ('00000000-0000-0000-0000-000000001c02', 'Left', 'Team', null, null, false, false);
insert into customer_groups (id, name, kind, product_discount_percent, stringing_labor_price) values
  ('00000000-0000-0000-0000-000000001901', 'Lions', 'team', 10, 15),
  ('00000000-0000-0000-0000-000000001902', 'Everything Free', 'club', 100, null),
  ('00000000-0000-0000-0000-000000001903', 'Closed Club', 'club', 20, null);
insert into customer_group_members (group_id, customer_id) values
  ('00000000-0000-0000-0000-000000001901', '00000000-0000-0000-0000-000000001c01'),
  ('00000000-0000-0000-0000-000000001902', '00000000-0000-0000-0000-000000001c01'),
  ('00000000-0000-0000-0000-000000001903', '00000000-0000-0000-0000-000000001c01');
update customer_groups set is_active = false where id = '00000000-0000-0000-0000-000000001903';

-- The fixture string sells at $20.
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');

-- ---------------------------------------------------------------------------
-- 1. The group's cut and the staff limit
-- ---------------------------------------------------------------------------
create temp table q1 as
select quote_sale('[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1,"unit_price":200,
                     "group_id":"00000000-0000-0000-0000-000000001901"}]'::jsonb,
                  '00000000-0000-0000-0000-000000001c01') as q;
select results_eq(
  $$ select (q->'lines'->0->>'line_discount_each')::numeric, (q->>'max_discount_percent')::numeric, jsonb_array_length(q->'problems') from q1 $$,
  $$ values (2.00::numeric, 0::numeric, 0) $$,
  'typing a higher price doesn''t make the group take more off: 10% of the $20 catalog price');

create temp table q2 as
select quote_sale('[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1,"unit_price":200,
                     "group_id":"00000000-0000-0000-0000-000000001901"}]'::jsonb,
                  '00000000-0000-0000-0000-000000001c01', '{"discount":1}'::jsonb) as q;
select is((select (q->>'max_discount_percent')::numeric from q2), 90.00, 'a 100% ticket discount on top is 90% off by staff');
select ok((select q->'problems'->0->>'message' from q2) like '90% off is over the staff limit of 0%%', 'so it needs an admin');

select tests.clear_authentication();
update settings set staff_discount_cap = 10 where id;
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
create temp table q3 as
select quote_sale('[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1,"unit_price":18,
                     "group_id":"00000000-0000-0000-0000-000000001901"}]'::jsonb,
                  '00000000-0000-0000-0000-000000001c01') as q;
select results_eq(
  $$ select (q->'lines'->0->>'unit_price')::numeric, (q->>'max_discount_percent')::numeric, jsonb_array_length(q->'problems') from q3 $$,
  $$ values (16.00::numeric, 10.00::numeric, 0) $$,
  'a $2 price match plus the group''s $2 counts as 10% by staff: within a 10% limit');
create temp table q4 as
select quote_sale('[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1,"unit_price":17,
                     "group_id":"00000000-0000-0000-0000-000000001901"}]'::jsonb,
                  '00000000-0000-0000-0000-000000001c01') as q;
select is((select jsonb_array_length(q->'problems') from q4), 1, 'a $3 price change on top of the group price is over it');
select tests.clear_authentication();
update settings set staff_discount_cap = 0 where id;
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');

create temp table q5 as
select quote_sale('[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1,"unit_price":20,
                     "group_id":"00000000-0000-0000-0000-000000001902"}]'::jsonb,
                  '00000000-0000-0000-0000-000000001c01') as q;
select results_eq(
  $$ select (q->'lines'->0->>'unit_price')::numeric, (q->'lines'->0->>'line_discount')::numeric, jsonb_array_length(q->'problems') from q5 $$,
  $$ values (0::numeric, 1::numeric, 0) $$,
  'a 100% group makes it free, without an admin');
create temp table q6 as
select quote_sale('[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1,"unit_price":1,
                     "group_id":"00000000-0000-0000-0000-000000001901"}]'::jsonb,
                  '00000000-0000-0000-0000-000000001c01') as q;
select results_eq(
  $$ select (q->'lines'->0->>'unit_price')::numeric, (q->'lines'->0->>'line_discount')::numeric from q6 $$,
  $$ values (0::numeric, 1::numeric) $$,
  'the cut is never more than the line: $1 typed, $2 group cut, sold at $0');

-- ---------------------------------------------------------------------------
-- record_sale refuses what the customer isn't entitled to
-- ---------------------------------------------------------------------------
select throws_like($$ select record_sale('[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1,"unit_price":20,
                                           "group_id":"00000000-0000-0000-0000-000000001901"}]'::jsonb,
                                        '00000000-0000-0000-0000-000000001c02', '[{"method":"cash","amount":19.49}]'::jsonb, null) $$,
                   'The customer on this ticket isn''t in Lions%', 'a sale for someone outside the group');
select throws_like($$ select record_sale('[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1,"unit_price":20,
                                           "group_id":"00000000-0000-0000-0000-000000001903"}]'::jsonb,
                                        '00000000-0000-0000-0000-000000001c01', '[{"method":"cash","amount":17.32}]'::jsonb, null) $$,
                   'Closed Club is no longer active%', 'a sale at an inactive group''s price');
select tests.clear_authentication();
delete from customer_group_members where group_id = '00000000-0000-0000-0000-000000001902';
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select throws_like($$ select record_sale('[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1,"unit_price":20,
                                           "group_id":"00000000-0000-0000-0000-000000001902"}]'::jsonb,
                                        '00000000-0000-0000-0000-000000001c01', '[{"method":"cash","amount":0.01}]'::jsonb, null) $$,
                   'The customer on this ticket isn''t in Everything Free%', 'a member taken out while the ticket was open');
select lives_ok($$ select record_sale('[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1,"unit_price":20,
                                        "group_id":"00000000-0000-0000-0000-000000001901"},
                                       {"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1,"unit_price":20}]'::jsonb,
                                     '00000000-0000-0000-0000-000000001c01', '[{"method":"cash","amount":41.14}]'::jsonb, null) $$,
                'a member''s sale with one group-priced line and one at full price');

-- ---------------------------------------------------------------------------
-- 2. Ready messages with links off
-- ---------------------------------------------------------------------------
select is(ready_template('{status_link}', ''), '', 'a template that is only the link comes out empty');
select is(ready_template('Track it: {status_link}', null), 'Track it:', 'a one-line text keeps its words');
select is(ready_template(E'Hi\nTrack: {status_link}', null), 'Hi' || E'\n', 'a longer one loses the link''s line');

select tests.clear_authentication();
update settings set status_link_base_url = null, ready_sms_body = '{status_link}', ready_email_subject = '{status_link}' where id;
insert into customer_rackets (id, customer_id, brand, model) values
  ('00000000-0000-0000-0000-000000001f01', '00000000-0000-0000-0000-000000001c01', 'Head', 'Speed');
insert into string_jobs (id, customer_racket_id, main_product_id, cross_product_id, main_brand, main_string, cross_brand, cross_string,
                         main_tension, cross_tension, price, strings_price, strung_by) values
  ('00000000-0000-0000-0000-000000001a01', '00000000-0000-0000-0000-000000001f01',
   '00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000b1', 'TestBrand', 'Test String 16', 'TestBrand', 'Test String 16',
   52, 52, 45, 45, 'Pat');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select advance_string_job('00000000-0000-0000-0000-000000001a01', 'complete');
select results_eq(
  $$ select channel, subject from notifications where string_job_id = '00000000-0000-0000-0000-000000001a01' order by channel $$,
  $$ values ('email'::text, 'Your racquet is ready'::text) $$,
  'an empty text isn''t queued; an empty subject gets a plain one');
select tests.clear_authentication();
update settings set status_link_base_url = 'https://shop.example.com' where id;

-- ---------------------------------------------------------------------------
-- 3. Status links
-- ---------------------------------------------------------------------------
set local role service_role;
select is((job_status_for_link((select status_token from string_jobs where id = '00000000-0000-0000-0000-000000001a01'))->>'balance_due')::numeric,
          40::numeric, 'the balance is at the best group labour price: $20 labour down to $15');
reset role;

-- A cancelled job with no cancelled_at runs from when it was entered, however recently it was edited.
update string_jobs set status = 'cancelled', cancelled_at = null, entered_at = now() - interval '40 days', updated_at = now()
 where id = '00000000-0000-0000-0000-000000001a01';
set local role service_role;
select is(job_status_for_link((select status_token from string_jobs where id = '00000000-0000-0000-0000-000000001a01')), null,
          'an old cancelled job''s link has expired, whatever its updated_at');
reset role;
update string_jobs set cancelled_at = now() - interval '2 days' where id = '00000000-0000-0000-0000-000000001a01';
set local role service_role;
select isnt(job_status_for_link((select status_token from string_jobs where id = '00000000-0000-0000-0000-000000001a01')), null,
            'one cancelled two days ago still works');
reset role;
update settings set status_link_days = 1 where id;
set local role service_role;
select is(job_status_for_link((select status_token from string_jobs where id = '00000000-0000-0000-0000-000000001a01')), null,
          'and stops when the shop keeps links for 1 day');
reset role;

update settings set status_link_base_url = 'HTTPS://Shop.Example.com/status/' where id;
select is(job_status_link('abc'), 'HTTPS://Shop.Example.com/status/abc', 'an address ending in /status isn''t doubled, and HTTPS in capitals is fine');
select throws_like($$ update settings set status_link_base_url = 'ftp://x.com' where id $$, '%ck_settings_status_link%', 'ftp is still refused');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
insert into customer_rackets (id, customer_id, brand, model) values
  ('00000000-0000-0000-0000-000000001f02', '00000000-0000-0000-0000-000000001c01', 'Babolat', 'Pure Aero');
insert into string_jobs (id, customer_racket_id, main_product_id, cross_product_id, main_tension, cross_tension, status_token)
values ('00000000-0000-0000-0000-000000001a02', '00000000-0000-0000-0000-000000001f02',
        '00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000b1', 52, 52, 'AAAAAAAAAAAAAAAAAAAAAA');
select tests.clear_authentication();
select results_eq(
  $$ select status_token <> 'AAAAAAAAAAAAAAAAAAAAAA', status_token ~ '^[A-Za-z0-9_-]{22}$' from string_jobs where id = '00000000-0000-0000-0000-000000001a02' $$,
  $$ values (true, true) $$, 'a token chosen by staff for a new job is replaced');

select tests.authenticate_as('00000000-0000-0000-0000-0000000001a3');
select throws_ok($$ select new_job_status_link('00000000-0000-0000-0000-000000001a02') $$,
                 '42501', null, 'an account waiting for approval can''t replace a link');
select tests.act_as_anon();
select throws_like($$ select ready_template('x', null) $$, '%permission denied%', 'signed-out visitors can''t call the template helper');
select tests.clear_authentication();
select is((select count(*)::int from pg_proc where proname = 'set_new_job_status_token' and prosecdef), 0, 'the token trigger runs with the caller''s rights');

select * from finish();
rollback;
