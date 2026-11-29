-- Employees change costs as well as prices (0127, the user's choice in the 4C
-- review): staff receive at a different cost, and edit a product's cost.
begin;
\ir helpers/setup.psql

select plan(5);

insert into vendors (id, name) values ('00000000-0000-0000-0000-0000000007e1', 'String House');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
create temp table po as
select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
  '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":6,"unit_cost":7.50}]', null) as id;
select set_purchase_order_status((select id from po), 'send');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select lives_ok(
  $$ select receive_purchase_order((select id from po),
       jsonb_build_array(jsonb_build_object('po_line_id', (select id from po_lines), 'qty', 2, 'unit_cost', 7.00)), null) $$,
  'staff receive at the cost that arrived');
select results_eq(
  $$ select unit_cost, (select received_by from po_receipts) from po_receipt_lines $$,
  $$ values (7.00::numeric, '00000000-0000-0000-0000-0000000000a1'::uuid) $$,
  'the delivery records their cost and who received it');
select is((select cost from products where id = '00000000-0000-0000-0000-0000000000b1'), 7.00::numeric,
          'and the product''s cost follows it');

select lives_ok($$ update products set cost = 6.75, sell_price = 22.00 where id = '00000000-0000-0000-0000-0000000000b1' $$,
                'staff edit a product''s cost and price');
select results_eq($$ select cost, sell_price from products where id = '00000000-0000-0000-0000-0000000000b1' $$,
                  $$ values (6.75::numeric, 22.00::numeric) $$, 'both are saved');

select * from finish();
rollback;
