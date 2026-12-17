-- Each store has its own drawers and End of Day (0156).
begin;
\ir helpers/setup.psql

select plan(31);

select tests.add_eastside();
update settings set time_zone = 'America/Chicago', cash_needs_drawer = true where id;
create function tests.today() returns date language sql as $$ select (now() at time zone 'America/Chicago')::date $$;
create function tests.sell(p_method text) returns uuid language sql as $$
  select public.record_sale('[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1,"unit_price":20}]', null,
                            jsonb_build_array(jsonb_build_object('method', p_method, 'amount', 21.65)), null);
$$;
grant execute on all functions in schema tests to authenticated;

-- Drawers ---------------------------------------------------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select tests.at_store('00000000-0000-0000-0000-0000000000f2');
select lives_ok($$ insert into drawers (name) values ('Main drawer') $$, 'two stores can each have a "Main drawer"');
select throws_ok($$ insert into drawers (name) values (' main DRAWER ') $$, '23505', null, 'one store can''t have two');
select throws_ok($$ update drawers set location_id = tests.main_store() $$, '42501', null, 'a drawer doesn''t change stores');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select throws_like($$ select tests.sell('cash') $$, 'Open Main drawer on the Cash drawer screen%',
                   'a store with one drawer uses it without being told');
select open_drawer((select id from drawers where location_id = '00000000-0000-0000-0000-0000000000f2'), '{"20": 5}');
select lives_ok($$ select tests.sell('cash') $$, 'and takes cash once it''s open');
select is((select d.location_id from sales s join drawer_sessions ds on ds.id = s.drawer_session_id join drawers d on d.id = ds.drawer_id),
          '00000000-0000-0000-0000-0000000000f2'::uuid, 'into Eastside''s drawer');
select tests.at_store(tests.main_store(), (select id from drawers where location_id = '00000000-0000-0000-0000-0000000000f2'));
select throws_like($$ select tests.sell('cash') $$, 'Open Main drawer on the Cash drawer screen%',
                   'a register at Main can''t put cash in Eastside''s open drawer, even naming it');
select lives_ok($$ select tests.sell('credit') $$, 'Main sells by card');

-- The report, by store and together -------------------------------------------------------------------
select is(report_day(tests.today(), '00000000-0000-0000-0000-0000000000f2') #>> '{payments,0,label}', 'Cash', 'Eastside took cash');
select is(report_day(tests.today(), tests.main_store()) #>> '{payments,0,label}', 'Card', 'Main took a card');
select is(report_day(tests.today(), tests.main_store()) -> 'drawers', '[]'::jsonb, 'Main had no drawer open');
-- Every store together is an admin's view (0157).
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select is((report_day(tests.today()) #>> '{sales,count}')::int, 2, 'together, two sales');
select is((report_day(tests.today()) #>> '{net,total}')::numeric,
          (report_day(tests.today(), tests.main_store()) #>> '{net,total}')::numeric
          + (report_day(tests.today(), '00000000-0000-0000-0000-0000000000f2') #>> '{net,total}')::numeric,
          'the stores add up to the shop');
select is(report_day(tests.today()) #>> '{drawers,0,store}', 'Eastside', 'together, each drawer names its store');
select ok(not (report_day(tests.today(), '00000000-0000-0000-0000-0000000000f2') -> 'drawers' -> 0 ? 'store'),
          'one store''s report doesn''t need to');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');

-- Each store closes its own day -----------------------------------------------------------------------------
select tests.at_store(tests.main_store());
select lives_ok($$ select close_day(tests.today()) $$, 'Main closes while Eastside''s drawer is still open');
select is((select report #>> '{sales,count}' from day_closes), '1', 'its saved report is only its own sale');
select ok(is_day_closed(tests.today()), 'the day is closed at Main');
select ok(not is_day_closed(tests.today(), '00000000-0000-0000-0000-0000000000f2'), 'and not at Eastside');
select is_empty($$ select unclosed_days(31) $$, 'Main has nothing left to close');
select throws_like($$ select tests.sell('credit') $$, 'That business day (%) has been closed%', 'Main can''t sell more today');
select throws_like($$ select open_drawer((select id from drawers where location_id = tests.main_store()), '{}') $$,
                   'That business day (%) has been closed%', 'or open its drawer');
select tests.at_store('00000000-0000-0000-0000-0000000000f2');
select results_eq($$ select unclosed_days(31) $$, $$ values (tests.today()) $$, 'Eastside still has today to close');
select lives_ok($$ select tests.sell('credit') $$, 'and keeps selling');
select lives_ok($$ select record_drawer_movement((select id from drawer_sessions), 'paid_out', 5, null) $$, 'and paying out');
select throws_like($$ select close_day(tests.today()) $$, 'Count and close every drawer first%', 'its own drawer has to be closed first');
select close_drawer((select id from drawer_sessions), '{"20": 5}');
select lives_ok($$ select close_day(tests.today()) $$, 'then it closes');
select is((select count(*)::int from day_closes where reopened_at is null), 2, 'one close for each store');

-- Reopening ----------------------------------------------------------------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select lives_ok($$ select reopen_day(tests.today()) $$, 'an admin reopens Eastside''s');
select ok(not is_day_closed(tests.today()), 'Eastside is open');
select ok(is_day_closed(tests.today(), tests.main_store()), 'Main stays closed');

select * from finish();
rollback;
