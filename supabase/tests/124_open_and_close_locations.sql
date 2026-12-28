-- Adding, changing and closing stores (0165), with the review's carry-over.
begin;
\ir helpers/setup.psql

select plan(29);

create function tests.eastside() returns uuid language sql as $$ select '00000000-0000-0000-0000-0000000000f2'::uuid $$;
create function tests.store(p_name text) returns uuid language sql as $$ select id from public.locations where name = p_name $$;
create function tests.today() returns date language sql as $$ select (now() at time zone 'America/Chicago')::date $$;
create function tests.where_is(p_barcode text) returns text language sql as $$
  select u.status || ' at ' || l.name from public.product_units u join public.locations l on l.id = u.location_id
   where u.barcode = p_barcode
$$;
grant execute on all functions in schema tests to authenticated;
update settings set time_zone = 'America/Chicago' where id;
insert into gift_cards (id, code) values ('00000000-0000-0000-0000-0000000006e1', 'GC-STORES');

-- The last store can't close; only admins open and close stores -----------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select throws_ok($$ select set_location_active(tests.main_store(), false) $$, '22023',
                 'Main store is the only store in use, so it can''t close', 'the only store in use can''t close');

-- Adding and changing stores ------------------------------------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select throws_ok($$ insert into locations (name) values ('Westside') $$, '42501', null, 'staff can''t add a store');
select throws_ok($$ select set_location_active(tests.main_store(), false) $$, '42501', null,
                 'or open and close one');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select lives_ok($$ insert into locations (name, address, tax_rate) values ('Westside', '1 West St', 7) $$,
                'an admin adds a store');
select throws_ok($$ insert into locations (name) values (' westside ') $$, '23505', null, 'store names are their own');
select throws_ok($$ insert into locations (name, is_active) values ('Northside', false) $$, '42501', null,
                 'a store is added open');
update locations set tax_rate = 7.5, uses_shop_reorder_points = false where name = 'Westside';
select is((select tax_rate || ' ' || uses_shop_reorder_points from locations where name = 'Westside'), '7.500 false',
          'and changes its tax rate and reorder points');
select throws_ok($$ update locations set is_active = false where name = 'Westside' $$, '42501', null,
                 'closing goes through set_location_active');
select lives_ok($$ select set_location_active(tests.store('Westside'), false) $$, 'an empty store closes');
select is(tests.store('Westside') in (select id from locations where is_active), false, 'Westside is closed');

-- A store with things left in it can't close --------------------------------------------------------
select tests.clear_authentication();
select tests.add_eastside();
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select tests.at_store(tests.eastside());
select receive_stock('00000000-0000-0000-0000-0000000000b1', 2, null, null, null);
select receive_units('00000000-0000-0000-0000-0000000000b2', '["EAST1"]');
select hold_ticket('Pat', null, '{"lines":[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1}]}');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select throws_ok($$ select set_location_active(tests.eastside(), false) $$, '22023',
                 'Eastside can''t close yet: 1 product in stock, 1 frame, 1 held ticket. Move, finish or cancel them first',
                 'Eastside still has stock, a frame and a held ticket');

-- Held tickets stay with their store ------------------------------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select tests.at_store(tests.main_store());
select throws_ok($$ select hold_ticket('Pat', null, '{"lines":[{"qty":1}]}', (select id from held_tickets)) $$,
                 'That held ticket was recalled at another register or has expired',
                 'Main can''t re-hold Eastside''s ticket');
delete from held_tickets;
select is((select count(*) from held_tickets)::int, 1, 'or delete it');
select tests.at_store(tests.eastside());
delete from held_tickets;

-- Sell everything at Eastside: the strings and EAST1, and a gift card ---------------------------------
select record_sale(jsonb_build_array(
         jsonb_build_object('product_id', '00000000-0000-0000-0000-0000000000b1', 'qty', 2, 'unit_price', 20),
         (select jsonb_build_object('product_id', product_id, 'product_unit_id', id, 'qty', 1, 'unit_price', 250)
            from product_units where barcode = 'EAST1'),
         jsonb_build_object('gift_card_id', '00000000-0000-0000-0000-0000000006e1', 'qty', 1, 'unit_price', 25)),
       '00000000-0000-0000-0000-0000000000c1', '[{"method":"credit","amount":338.93}]', 'east');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select lives_ok($$ select set_location_active(tests.eastside(), false) $$, 'with nothing left, Eastside closes');

-- Nothing new at a closed store ---------------------------------------------------------------------
select tests.clear_authentication();
select throws_ok($$ insert into inventory_txns (txn_type, product_id, qty, location_id)
                    values ('receive', '00000000-0000-0000-0000-0000000000b1', 1, tests.eastside()) $$,
                 '22023', 'Eastside is closed, so nothing new can be recorded there', 'no stock comes into a closed store');
select throws_ok($$ insert into stock_transfers (from_location_id, to_location_id) values (tests.main_store(), tests.eastside()) $$,
                 '22023', 'Eastside is closed, so nothing new can be recorded there', 'nor is a transfer made to it');

-- A register still set to Eastside ------------------------------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select tests.at_store(tests.eastside());
select is(current_location_id(), tests.main_store(), 'a register set to a closed store is in the only store left');

-- Refund at Main of Eastside's sale, after Eastside closed ---------------------------------------------
select lives_ok(
  $$ select record_refund((select id from sales where note = 'east'),
       (select jsonb_agg(jsonb_build_object('sale_line_id', l.id, 'qty', l.qty))
          from sale_lines l join sales s on s.id = l.sale_id where s.note = 'east' and l.gift_card_id is null),
       '[{"method":"store_credit","amount":313.93}]', null, null) $$,
  'Main takes back what Eastside sold');
select is(tests.where_is('EAST1'), 'in_stock at Main store', 'the frame is in stock at Main');
select is((select on_hand from location_stock where location_id = tests.main_store()
            and product_id = '00000000-0000-0000-0000-0000000000b1'), 12::numeric, 'the strings too');

-- Each store's day: the gift card at Eastside, the store credit at Main ------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select is((report_day(tests.today(), tests.eastside()) #>> '{sales,gift_cards}')::numeric, 25.00, 'Eastside sold the gift card');
select is((report_day(tests.today(), tests.main_store()) #>> '{sales,gift_cards}')::numeric, 0::numeric, '…not Main');
select is((select p ->> 'given_back' from jsonb_array_elements(report_day(tests.today(), tests.main_store()) -> 'payments') p
            where p ->> 'label' = 'Store credit')::numeric, 313.93, 'Main gave the store credit');

-- Several stores, the register's closed --------------------------------------------------------------
select lives_ok($$ select set_location_active(tests.store('Westside'), true) $$, 'Westside opens again');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select tests.at_store(tests.eastside());
select throws_ok($$ select current_location_id() $$, '22023', 'Choose which store this register is in first',
                 'with two others open, a register set to Eastside has to choose');

-- Moving a job: recorded, and its retired strings come along -------------------------------------------
select tests.clear_authentication();
insert into customer_rackets (id, customer_id, model)
values ('00000000-0000-0000-0000-0000000000e9', '00000000-0000-0000-0000-0000000000c1', 'Racquet');
insert into inventory_txns (txn_type, product_id, qty, location_id)
values ('receive', '00000000-0000-0000-0000-0000000000b1', 1, tests.store('Westside'));
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select tests.at_store(tests.main_store());
insert into string_jobs (id, customer_racket_id, main_product_id, cross_product_id, main_tension, cross_tension, price)
values ('00000000-0000-0000-0000-000000000019', '00000000-0000-0000-0000-0000000000e9',
        '00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000b1', 50, 50, 20);
select tests.clear_authentication();
update products set is_active = false where id = '00000000-0000-0000-0000-0000000000b1';
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select lives_ok($$ select move_string_job('00000000-0000-0000-0000-000000000019', tests.store('Westside')) $$,
                'a waiting job moves with a string retired since');
select results_eq($$ select from_location_id, to_location_id, moved_by from string_job_moves $$,
                  $$ values (tests.main_store(), tests.store('Westside'), '00000000-0000-0000-0000-0000000000a1'::uuid) $$,
                  'the move is recorded: from, to and who');
-- The status page: "plus tax" when the store it's paid at could add it ------------------------------
select tests.clear_authentication();
update settings set tax_stringing = true, status_link_base_url = 'https://shop.example.com' where id;
update locations set tax_rate = 0 where name = 'Westside';
create function tests.plus_tax() returns boolean language sql as $$
  select (public.job_status_for_link(status_token) ->> 'plus_tax')::boolean
    from public.string_jobs where id = '00000000-0000-0000-0000-000000000019'
$$;
select is(tests.plus_tax(), true, 'Westside charges no tax, but Main would if it''s paid there');
update settings set tax_rate = 0 where id;
select is(tests.plus_tax(), false, 'with no store taxing it, no tax');

select * from finish();
rollback;
