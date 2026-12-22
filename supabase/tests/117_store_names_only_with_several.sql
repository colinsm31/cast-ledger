-- A closed store doesn't bring back store names (0158).
begin;
\ir helpers/setup.psql

select plan(6);

select tests.add_eastside();
update settings set time_zone = 'America/Chicago', block_oversell = true, status_link_base_url = 'https://shop.test' where id;
create function tests.today() returns date language sql as $$ select (now() at time zone 'America/Chicago')::date $$;
create function tests.new_job(p_id uuid) returns void language sql as $$
  insert into public.customer_rackets (id, customer_id, model) values (p_id, '00000000-0000-0000-0000-0000000000c1', 'Racquet');
  insert into public.string_jobs (id, customer_racket_id, main_product_id, cross_product_id, main_tension, cross_tension, price)
  values (p_id, p_id, '00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000b1', 50, 50, 30);
$$;
create function tests.status_page_store() returns text language sql as $$
  select public.job_status_for_link(status_token) ->> 'store_name' from public.string_jobs
   where id = '00000000-0000-0000-0000-000000000021'
$$;
grant execute on all functions in schema tests to authenticated;

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select tests.at_store(tests.main_store());
select open_drawer((select id from drawers where location_id = tests.main_store() order by created_at limit 1), '{"20": 5}');
select tests.new_job('00000000-0000-0000-0000-000000000021');
select new_job_status_link('00000000-0000-0000-0000-000000000021');
-- Write off the rest of Main's string, so the next job finds none.
select adjust_stock('00000000-0000-0000-0000-0000000000b1',
                    -(select available from location_available
                       where location_id = tests.main_store() and product_id = '00000000-0000-0000-0000-0000000000b1'), null);

-- Two stores in use: names show ----------------------------------------------------------------------
select is(report_day(tests.today()) #>> '{drawers,0,store}', 'Main store', 'two stores: the all-stores report names the drawer''s store');
select tests.clear_authentication();
select is(tests.status_page_store(), 'Main store', 'and the status page the job''s');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select tests.at_store(tests.main_store());
select throws_ok($$ select tests.new_job('00000000-0000-0000-0000-000000000022') $$, 'P0001',
                 'TestBrand Test String 16 (Natural 16) has none available at Main store', 'and "none available" says where');

-- The second store closed: back to one store's wording ----------------------------------------------
select tests.clear_authentication();
update locations set is_active = false where id = '00000000-0000-0000-0000-0000000000f2';
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select tests.at_store(tests.main_store());
select ok(not (report_day(tests.today()) -> 'drawers' -> 0 ? 'store'), 'one store in use: no store on the drawer');
select throws_ok($$ select tests.new_job('00000000-0000-0000-0000-000000000023') $$, 'P0001',
                 'TestBrand Test String 16 (Natural 16) has none available', 'nor in "none available"');
select tests.clear_authentication();
select is(tests.status_page_store(), null, 'nor on the status page');

select * from finish();
rollback;
