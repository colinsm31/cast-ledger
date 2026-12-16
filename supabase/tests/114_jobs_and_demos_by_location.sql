-- String jobs and demos belong to a store (0155).
begin;
\ir helpers/setup.psql

select plan(30);

select tests.add_eastside();
update locations set tax_rate = 10, address = E'2 East St\nEastside' where name = 'Eastside';
update settings set block_oversell = true, tax_stringing = true, shop_address = '1 Main St',
                    status_link_base_url = 'https://shop.test', ready_sms_body = 'Ready at {store}' where id;
update customers set sms_opt_in = true, phone_number = '312-555-0100' where id = '00000000-0000-0000-0000-0000000000c1';
create function tests.new_job(p_id uuid) returns void language sql as $$
  insert into public.customer_rackets (id, customer_id, model) values (p_id, '00000000-0000-0000-0000-0000000000c1', 'Racquet');
  insert into public.string_jobs (id, customer_racket_id, main_product_id, cross_product_id, main_tension, cross_tension, price, strung_by)
  values (p_id, p_id, '00000000-0000-0000-0000-0000000000b1',
          '00000000-0000-0000-0000-0000000000b1', 50, 50, 30, 'Sam');
$$;
create function tests.string_at(p_store text) returns text language sql as $$
  select a.on_hand::int || '/' || a.available::int from public.location_available a join public.locations l on l.id = a.location_id
   where l.name = p_store and a.product_id = '00000000-0000-0000-0000-0000000000b1';
$$;
grant execute on all functions in schema tests to authenticated;

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');

-- Availability is the job's store's -----------------------------------------------------------
select tests.at_store('00000000-0000-0000-0000-0000000000f2');
select throws_ok($$ select tests.new_job('00000000-0000-0000-0000-000000000011') $$, 'P0001',
                 'TestBrand Test String 16 (Natural 16) has none available at Eastside', 'Eastside has none, whatever Main has');
select receive_stock('00000000-0000-0000-0000-0000000000b1', 1, null, null, null);
select lives_ok($$ select tests.new_job('00000000-0000-0000-0000-000000000011') $$, 'with one at Eastside, it can');
select is((select location_id from string_jobs), '00000000-0000-0000-0000-0000000000f2'::uuid, 'the job is Eastside''s');
select is(tests.string_at('Eastside'), '1/0', 'its string is reserved there');
select is(tests.string_at('Main store'), '10/10', 'and nothing at Main');
select throws_like($$ select tests.new_job('00000000-0000-0000-0000-000000000012') $$, '%has none available at Eastside',
                   'a second job there has no string');

-- Moving a job ----------------------------------------------------------------------------------
select throws_ok($$ update string_jobs set location_id = tests.main_store() $$, '42501', null,
                 'the store can''t be changed around the check');
select throws_ok($$ select move_string_job(gen_random_uuid(), tests.main_store()) $$, 'P0001', null, 'an unknown job is refused');
select throws_ok($$ select move_string_job('00000000-0000-0000-0000-000000000011', gen_random_uuid()) $$, '22023',
                 'Choose a store that''s in use', 'and an unknown store');
select lives_ok($$ select move_string_job('00000000-0000-0000-0000-000000000011', tests.main_store()) $$, 'it moves to Main');
select is(tests.string_at('Main store'), '10/9', 'Main now holds the string');
select is(tests.string_at('Eastside'), '1/1', 'and Eastside''s is free');
select tests.new_job('00000000-0000-0000-0000-000000000012');
select throws_ok($$ select move_string_job('00000000-0000-0000-0000-000000000011', '00000000-0000-0000-0000-0000000000f2') $$,
                 'P0001', 'TestBrand Test String 16 (Natural 16) has none available at Eastside',
                 'it can''t move back once Eastside''s last string is promised');
select lives_ok($$ select move_string_job('00000000-0000-0000-0000-000000000012', '00000000-0000-0000-0000-0000000000f2') $$,
                'moving to where it already is does nothing');
select lives_ok($$ update string_jobs set main_tension = 55 where id = '00000000-0000-0000-0000-000000000012' $$,
                'a job holding the last string can still be edited');
select tests.at_store(tests.main_store());
select lives_ok($$ update string_jobs set cross_tension = 54 where id = '00000000-0000-0000-0000-000000000012' $$,
                'from any store');

-- Completing uses the job's store's strings ----------------------------------------------------------
select is(advance_string_job('00000000-0000-0000-0000-000000000012', 'complete'), 'complete', 'completed at Main''s register');
select is(tests.string_at('Eastside'), '0/0', 'the string came out of Eastside''s stock');
select is(tests.string_at('Main store'), '10/9', 'not Main''s');
select throws_ok($$ select move_string_job('00000000-0000-0000-0000-000000000012', tests.main_store()) $$, '22023',
                 'Only a job that hasn''t been strung yet can move to another store (this one is complete)',
                 'a strung job stays');
select is((select body from notifications where string_job_id = '00000000-0000-0000-0000-000000000012' and channel = 'sms'),
          'Ready at Eastside', 'the ready message says which store');
select lives_ok($$ select record_sale('[{"string_job_id":"00000000-0000-0000-0000-000000000012","qty":1,"unit_price":30}]',
                                      '00000000-0000-0000-0000-0000000000c1', '[{"method":"credit","amount":32.48}]', 'pickup') $$,
                'it can be paid for at Main, at Main''s tax');

-- Demos ----------------------------------------------------------------------------------------------------
select receive_units('00000000-0000-0000-0000-0000000000b2', '["DEMO1"]');
select set_unit_status((select id from product_units where barcode = 'DEMO1'), 'demo', null);
select tests.at_store('00000000-0000-0000-0000-0000000000f2');
select throws_ok($$ select check_out_demo((select id from product_units where barcode = 'DEMO1'), '00000000-0000-0000-0000-0000000000c1') $$,
                 'P0001', 'This frame is recorded at Main store: transfer it here before lending it', 'another store''s demo isn''t lent');
select tests.at_store(tests.main_store());
select lives_ok($$ select check_out_demo((select id from product_units where barcode = 'DEMO1'), '00000000-0000-0000-0000-0000000000c1') $$,
                'its own store lends it');
select tests.at_store('00000000-0000-0000-0000-0000000000f2');
select is(check_in_demo((select id from demo_loans)), 'demo', 'it can come back to Eastside');
select results_eq($$ select u.location_id, d.location_id from product_units u join demo_loans d on d.product_unit_id = u.id $$,
                  $$ values ('00000000-0000-0000-0000-0000000000f2'::uuid, tests.main_store()) $$,
                  'the frame is now at Eastside, and the loan was Main''s');

-- What customers see -------------------------------------------------------------------------------------------
select tests.clear_authentication();
select is((select job_status_for_link(status_token) - array['entered_at', 'promised_at', 'mains', 'crosses']
             ->> 'shop_address' from string_jobs where id = '00000000-0000-0000-0000-000000000012'),
          E'2 East St\nEastside', 'the status page shows the job''s store''s address');
select is((select job_status_for_link(status_token) ->> 'store_name' from string_jobs where id = '00000000-0000-0000-0000-000000000011'),
          'Main store', 'and its name');
select ok(receipt_email_content((select id from sales where note = 'pickup'), 'UTC')::text like '%1 Main St%',
          'a receipt shows the address of the store that rang it, the shop''s when it has none of its own');
update sales set location_id = '00000000-0000-0000-0000-0000000000f2' where note = 'pickup';
select ok(receipt_email_content((select id from sales where note = 'pickup'), 'UTC')::text like '%2 East St%', '…or its own');

select * from finish();
rollback;
