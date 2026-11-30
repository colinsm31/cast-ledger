-- A product's price and cost history (0130).
begin;
\ir helpers/setup.psql

select plan(11);

-- A product's first price and cost start its history (0134) ---------------------------
select results_eq(
  $$ select field, old_value, new_value, source from product_price_changes
      where product_id = '00000000-0000-0000-0000-0000000000b1' order by field $$,
  $$ values ('cost'::text, null::numeric, 8.00::numeric, 'created'::text), ('sell_price', null, 20.00, 'created') $$,
  'a new product records its first price and cost');
insert into products (id, category_id, name, sell_price) values
  ('00000000-0000-0000-0000-0000000009a1', '00000000-0000-0000-0000-0000000000d1', 'No Cost Yet', 5);
select results_eq(
  $$ select field, new_value from product_price_changes where product_id = '00000000-0000-0000-0000-0000000009a1' $$,
  $$ values ('sell_price'::text, 5.00::numeric) $$, 'a cost not set yet isn''t recorded');

-- Staff edit a product: each changed field is recorded --------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
update products set sell_price = 22.00, cost = 7.40 where id = '00000000-0000-0000-0000-0000000000b1';
select results_eq(
  $$ select field, old_value, new_value, source, changed_by from product_price_changes where source <> 'created' order by field $$,
  $$ values ('cost'::text, 8.00::numeric, 7.40::numeric, 'edit'::text, '00000000-0000-0000-0000-0000000000a1'::uuid),
            ('sell_price', 20.00, 22.00, 'edit', '00000000-0000-0000-0000-0000000000a1') $$,
  'a price and a cost change, each with the old and new amounts and who made them');

update products set sell_price = 22.00, name = 'Test String 16 Natural' where id = '00000000-0000-0000-0000-0000000000b1';
select is((select count(*)::int from product_price_changes where source <> 'created'), 2,
          'saving the same price, or other fields, records nothing');

update products set cost = null where id = '00000000-0000-0000-0000-0000000000b1';
-- (One test transaction shares one timestamp, so the row is found by its old value.)
select results_eq($$ select old_value, new_value from product_price_changes where field = 'cost' and old_value = 7.40 $$,
                  $$ values (7.40::numeric, null::numeric) $$, 'clearing a cost is recorded too');

-- Receiving marks its cost changes -------------------------------------------------------
select tests.clear_authentication();
insert into vendors (id, name) values ('00000000-0000-0000-0000-0000000007e1', 'String House');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
create temp table po as
select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
  '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":4,"unit_cost":6.90}]', null) as id;
select set_purchase_order_status((select id from po), 'send');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select receive_purchase_order((select id from po),
  jsonb_build_array(jsonb_build_object('po_line_id', (select id from po_lines), 'qty', 4)), null);
select results_eq(
  $$ select old_value, new_value, source, changed_by from product_price_changes
      where field = 'cost' and source = 'receiving' $$,
  $$ values (null::numeric, 6.90::numeric, 'receiving'::text, '00000000-0000-0000-0000-0000000000a1'::uuid) $$,
  'a cost changed by receiving says so, with who received it');

-- Reading and writing ---------------------------------------------------------------------
select is((select count(*)::int from product_price_changes where product_id = '00000000-0000-0000-0000-0000000000b1'), 6,
          'staff read the history');
select throws_ok($$ insert into product_price_changes (product_id, field, new_value)
                    values ('00000000-0000-0000-0000-0000000000b1', 'cost', 1) $$, '42501', null,
                 'nobody writes the history directly');
select throws_ok($$ delete from product_price_changes $$, '42501', null, 'or deletes it');
select tests.clear_authentication();
select tests.create_staff('00000000-0000-0000-0000-0000000000a3', 'pending@test.local', 'pending');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a3');
select is((select count(*)::int from product_price_changes), 0, 'an account waiting for approval sees none');
select tests.clear_authentication();
select is((select has_function_privilege('authenticated', 'log_product_price_change()', 'execute')), false,
          'the trigger function can''t be called by signed-in users');

select * from finish();
rollback;
