-- Ordering and reordering per store (0161).
begin;
\ir helpers/setup.psql

select plan(23);

create function tests.eastside() returns uuid language sql as $$ select '00000000-0000-0000-0000-0000000000f2'::uuid $$;
create function tests.point(p_store uuid) returns text language sql as $$
  select coalesce(reorder_point::text, 'none') || case when is_low then ' low' else '' end
    from public.location_stock where product_id = '00000000-0000-0000-0000-0000000000b1' and location_id = p_store
$$;
create table tests.ids (name text primary key, id uuid);
grant usage on schema tests to authenticated;
grant all on tests.ids to authenticated;
create function tests.id(p_name text) returns uuid language sql as $$ select id from tests.ids where name = p_name $$;
grant execute on all functions in schema tests to authenticated;

insert into vendors (id, name, email) values ('00000000-0000-0000-0000-0000000007e1', 'Racquet Supply Co', 'orders@supply.test');
update products set reorder_point = 12, vendor_id = '00000000-0000-0000-0000-0000000007e1'
 where id = '00000000-0000-0000-0000-0000000000b1';
update settings set shop_address = E'1 Main St\nSpringfield' where id;
select tests.add_eastside();
update locations set address = E'9 East Ave\nSpringfield' where id = tests.eastside();

-- Reorder points per store -------------------------------------------------------------------
select is(tests.point(tests.main_store()), '12 low', 'Main uses the product''s point: 10 on hand is low');
select is(tests.point(tests.eastside()), '12 low', 'so does a new store, while it uses the shop''s points');
update locations set uses_shop_reorder_points = false where id = tests.eastside();
select is(tests.point(tests.eastside()), 'none', 'a store that doesn''t has no point, so nothing is low (6D review)');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select throws_ok($$ select set_location_reorder_point(tests.eastside(), '00000000-0000-0000-0000-0000000000b1', 3) $$,
                 '42501', null, 'only an admin sets a store''s point');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select throws_ok($$ select set_location_reorder_point(tests.eastside(), '00000000-0000-0000-0000-0000000000b1', -1) $$,
                 '22023', 'Enter a reorder point from 0 to 99,999', 'a sensible point');
select lives_ok($$ select set_location_reorder_point(tests.eastside(), '00000000-0000-0000-0000-0000000000b1', 3) $$,
                'an admin sets Eastside''s own point');
select is(tests.point(tests.eastside()), '3 low', 'Eastside''s own point applies (0 on hand)');
select set_location_reorder_point(tests.main_store(), '00000000-0000-0000-0000-0000000000b1', 4);
select is(tests.point(tests.main_store()), '4', 'a store''s own point wins over the product''s');
select set_location_reorder_point(tests.main_store(), '00000000-0000-0000-0000-0000000000b1', null);
select is(tests.point(tests.main_store()), '12 low', 'clearing it goes back to the product''s');

-- Orders are delivered to a store ------------------------------------------------------------------
select tests.at_store(tests.main_store());
insert into tests.ids values ('here', save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
  '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":6}]', null));
select is((select location_id from purchase_orders where id = tests.id('here')), tests.main_store(),
          'a new order goes to this register''s store');
insert into tests.ids values ('east', save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
  '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":4},{"product_id":"00000000-0000-0000-0000-0000000000b2","qty":1}]',
  null, tests.eastside()));
select is((select location_id from purchase_orders where id = tests.id('east')), tests.eastside(), 'or to the store chosen');
select save_purchase_order(tests.id('here'), '00000000-0000-0000-0000-0000000007e1',
  '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":6}]', null);
select is((select location_id from purchase_orders where id = tests.id('here')), tests.main_store(),
          'saving without a store keeps where it''s going');
select tests.clear_authentication();
insert into locations (id, name, is_active) values ('00000000-0000-0000-0000-0000000000f3', 'Old store', false);
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select tests.at_store(tests.main_store());
select throws_ok($$ select save_purchase_order(tests.id('here'), '00000000-0000-0000-0000-0000000007e1',
                   '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":6}]', null, '00000000-0000-0000-0000-0000000000f3') $$,
                 '22023', 'That store isn''t in use', 'not to a closed store');

-- The emailed order ships to its store.
select tests.clear_authentication();
select is((select purchase_order_email_content(tests.id('east')) ->> 'text') ~ '9 East Ave' and
          (select purchase_order_email_content(tests.id('east')) ->> 'text') ~ 'Ship to: Eastside', true,
          'the email names the store and its address');
select is((select purchase_order_email_content(tests.id('here')) ->> 'text') ~ '1 Main St', true,
          'a store without its own address uses the shop''s');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select tests.at_store(tests.main_store());

-- Received at Main, it goes into Eastside.
select set_purchase_order_status(tests.id('east'), 'send');
select receive_purchase_order(tests.id('east'),
  jsonb_build_array(jsonb_build_object('po_line_id', (select id from po_lines where purchase_order_id = tests.id('east') and product_id = '00000000-0000-0000-0000-0000000000b1'), 'qty', 3),
                    jsonb_build_object('po_line_id', (select id from po_lines where purchase_order_id = tests.id('east') and product_id = '00000000-0000-0000-0000-0000000000b2'), 'qty', 1, 'barcodes', jsonb_build_array('PO-RQ-1'))),
  null);
select is((select trim_scale(on_hand) from location_stock where product_id = '00000000-0000-0000-0000-0000000000b1'
            and location_id = tests.eastside()), 3::numeric, 'the strings are at Eastside, whoever checked them in');
select is((select location_id from product_units where barcode = 'PO-RQ-1'), tests.eastside(), 'and the frame');
select is((select location_id from po_receipts where purchase_order_id = tests.id('east')), tests.eastside(),
          'the receipt is Eastside''s');
select lives_ok($$ select save_purchase_order(tests.id('here'), '00000000-0000-0000-0000-0000000007e1',
                   '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":6}]', null, tests.eastside()) $$,
                'an order with nothing in yet can move to another store');
select save_purchase_order(tests.id('here'), '00000000-0000-0000-0000-0000000007e1',
  '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":6}]', null, tests.main_store());
select throws_ok($$ select save_purchase_order(tests.id('east'), '00000000-0000-0000-0000-0000000007e1',
                   '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":4},{"product_id":"00000000-0000-0000-0000-0000000000b2","qty":1}]',
                   null, tests.main_store()) $$,
                 '22023', 'PO-' || (select number from purchase_orders where id = tests.id('east'))
                   || ' has items received at Eastside; where it''s delivered can''t change', 'but not once something came in');

-- Reorder suggestions per store, counting what's on the way ------------------------------------------
select tests.at_store(tests.main_store());
select send_stock_transfer(save_stock_transfer(null, tests.eastside(),
  '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":2}]', '[]'));
select set_location_reorder_point(tests.eastside(), '00000000-0000-0000-0000-0000000000b1', 6);
select is((select on_hand || '/' || on_order || '/' || on_the_way || '/' || other_stores || '/' || suggested_qty
             from report_reorder_suggestions(8, 'America/Chicago', tests.eastside())
            where product_id = '00000000-0000-0000-0000-0000000000b1'),
          '3.000/1.000/2.000/8.000/0', 'Eastside: 3 here, 1 still on order, 2 on the way, 8 at Main, so none to order');
select is((select on_hand || '/' || on_the_way || '/' || other_stores || '/' || suggested_qty
             from report_reorder_suggestions(8, 'America/Chicago', null)
            where product_id = '00000000-0000-0000-0000-0000000000b1'),
          '11.000/2.000/0/0', 'the whole shop: 11 on shelves plus 2 on the way');

-- Receiving outside an order goes into this register's store.
select tests.at_store(tests.eastside());
insert into tests.ids values ('received', receive_stock('00000000-0000-0000-0000-0000000000b1', 1, 8, null, null));
select is((select location_id from inventory_txns where id = tests.id('received')),
          tests.eastside(), 'receive_stock records this register''s store');

select * from finish();
rollback;
