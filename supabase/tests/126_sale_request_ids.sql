-- A sale sent twice is saved once (0167).
begin;
\ir helpers/setup.psql

select plan(23);

create function tests.strings() returns uuid language sql as $$ select '00000000-0000-0000-0000-0000000000b1'::uuid $$;
-- A cash sale of strings, sent with the register's id.
create function tests.ring(p_id uuid, p_qty integer default 1, p_paid numeric default null, p_note text default null)
returns uuid language sql as $$
  select record_sale(jsonb_build_array(jsonb_build_object('product_id', tests.strings(), 'qty', p_qty, 'unit_price', 20, 'list_price', 20)),
                     null, jsonb_build_array(jsonb_build_object('method', 'cash', 'amount', coalesce(p_paid, 21.65 * p_qty))),
                     p_note, null, null, p_id);
$$;
create function tests.on_hand() returns numeric language sql as $$
  select sum(qty) from inventory_txns where product_id = tests.strings();
$$;
grant execute on all functions in schema tests to authenticated;

-- A ticket sent again after a lost reply -------------------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select is(tests.ring('11111111-1111-4111-8111-111111111111'), '11111111-1111-4111-8111-111111111111'::uuid,
          'the sale gets the id the register chose');
select is(tests.ring('11111111-1111-4111-8111-111111111111'), '11111111-1111-4111-8111-111111111111'::uuid,
          'sent again: the same sale comes back');
select is((select count(*)::int from sales), 1, 'saved once');
select is((select count(*)::int from sale_payments), 1, 'paid once');
select is(tests.on_hand(), 9::numeric, 'one taken off stock');

-- The order the keys arrive in doesn't matter
select lives_ok($$ select record_sale('[{"list_price":20,"unit_price":20,"qty":1,"product_id":"00000000-0000-0000-0000-0000000000b1"}]',
  null, '[{"amount":21.65,"method":"cash"}]', null, null, null, '11111111-1111-4111-8111-111111111111') $$,
  'the same request with its fields in another order is still a repeat');

-- The same id for something else ------------------------------------------------------------------
select throws_like($$ select tests.ring('11111111-1111-4111-8111-111111111111', 2) $$, '%already been rung up%', 'other items: refused');
select throws_like($$ select tests.ring('11111111-1111-4111-8111-111111111111', 1, 21.65, 'gift') $$, '%already been rung up%',
                   'anything else different: refused');
select is((select count(*)::int from sales), 1, 'and nothing was saved');

-- A repeat is answered whatever changed since -------------------------------------------------------
select tests.clear_authentication();
update products set sell_price = 25 where id = tests.strings();
update settings set block_oversell = true, time_zone = 'America/Chicago' where id;
insert into inventory_txns (txn_type, product_id, qty) values ('adjust', tests.strings(), -9);
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select close_day(shop_day(now()));
select lives_ok($$ select tests.ring('11111111-1111-4111-8111-111111111111') $$,
                'price moved, none left and the day closed: the repeat still returns the saved sale');
select throws_like($$ select tests.ring('22222222-2222-4222-8222-222222222222') $$, '%closed%', 'a new sale is still refused');
select is((select count(*)::int from sales), 1, 'still one sale');

select tests.clear_authentication();
select tests.add_eastside();
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select lives_ok($$ select tests.ring('11111111-1111-4111-8111-111111111111') $$, 'nor does the repeat need to know the store');
select throws_like($$ select tests.ring('22222222-2222-4222-8222-222222222222') $$, 'Choose which store%', 'a new sale does');
select tests.at_store(tests.main_store());

-- A refused sale leaves its id free --------------------------------------------------------------------
select tests.clear_authentication();
delete from day_closes;
update products set sell_price = 20 where id = tests.strings();
update settings set block_oversell = false where id;
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select throws_like($$ select tests.ring('22222222-2222-4222-8222-222222222222', 1, 5) $$, '%must equal the sale total%', 'wrong payment: refused');
select lives_ok($$ select tests.ring('22222222-2222-4222-8222-222222222222', 2) $$, 'the ticket is corrected and rung with the same id');

-- Without an id, as before -----------------------------------------------------------------------------
select isnt(tests.ring(null), tests.ring(null), 'two sales with no id are two sales');
select is((select count(*)::int from sales where request_hash is null), 2, 'with no fingerprint');
select tests.clear_authentication();
update sales set request_hash = null where id = '22222222-2222-4222-8222-222222222222';
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select throws_like($$ select tests.ring('22222222-2222-4222-8222-222222222222', 2) $$, '%already been rung up%',
                   'the id of a sale with no fingerprint can''t be used');

-- Who can call it -------------------------------------------------------------------------------------------
select tests.clear_authentication();
select tests.create_staff('00000000-0000-0000-0000-0000000000a9', 'pending@test.local', 'pending');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a9');
select throws_ok($$ select tests.ring('11111111-1111-4111-8111-111111111111') $$, '42501', null,
                 'an account not yet approved isn''t told whether a sale exists');
select tests.clear_authentication();
select ok(not has_function_privilege('anon', 'record_sale(jsonb, uuid, jsonb, text, jsonb, uuid, uuid)', 'execute'),
          'signed-out visitors can''t ring a sale');
select ok(not has_function_privilege('authenticated', 'sale_request_hash(jsonb, uuid, jsonb, text, jsonb, uuid)', 'execute'),
          'the fingerprint function is internal');
select is((select count(*)::int from pg_proc where proname = 'record_sale'), 1, 'one record_sale, so no call is ambiguous');

select * from finish();
rollback;
