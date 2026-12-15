-- An import never mixes up two products or two customers (0146).
begin;
\ir helpers/setup.psql

select plan(43);

-- Fixtures: the string b1 (UPC 012345678905, Natural, 16), the racquet b2,
-- and Pat Tester c1, (225)555-0100, pat@test.local.
select tests.clear_authentication();
insert into categories (id, name) values ('00000000-0000-0000-0000-00000000ca01', 'pgTAP Bags');
insert into attribute_defs (category_id, name, value_type) values
  ('00000000-0000-0000-0000-00000000ca01', 'capacity', 'number'),
  ('00000000-0000-0000-0000-00000000ca01', 'wheels', 'bool');
insert into products (id, category_id, brand, name, attributes, sell_price, sku, barcode) values
  ('00000000-0000-0000-0000-00000000bb01', '00000000-0000-0000-0000-00000000ca01', 'Head', 'pgTAP Tour Bag',
   '{"capacity": 6, "wheels": true}', 80, null, null),
  ('00000000-0000-0000-0000-00000000bb02', '00000000-0000-0000-0000-00000000ca01', 'Head', 'pgTAP Coded', '{}', 10, 'SKU-1', '111111111117'),
  ('00000000-0000-0000-0000-00000000bb03', '00000000-0000-0000-0000-00000000ca01', 'Head', 'pgTAP Twin', '{}', 10, null, '222222222224'),
  ('00000000-0000-0000-0000-00000000bb04', '00000000-0000-0000-0000-00000000ca01', 'Head', 'pgTAP Twin', '{}', 10, null, '333333333331'),
  ('00000000-0000-0000-0000-00000000bb05', '00000000-0000-0000-0000-00000000ca01', 'Head', 'pgTAP No Vendor', '{}', 10, null, null);

select is(import_number('"1,299.00"'), 1299.00, 'a thousands comma');
select is(import_number('"$1,299"'), 1299.0, 'with a dollar sign');
select is(import_number('"12,50"'), 'NaN'::numeric, 'a decimal comma isn''t read as 1250');
select is(import_number('"(1.00)"'), 'NaN'::numeric, 'brackets aren''t a number');
select is(import_bool('"Yes"'), true, 'yes');
select is(import_bool('"N"'), false, 'no');
select is(import_bool('"maybe"'), null::boolean, 'neither');
select is(import_phone_key('555-555-5555'), null, 'a placeholder phone never matches');
select is(import_phone_key('+1 (225) 555 0100'), '2255550100', 'a real one does');
select is(import_same_first_name('Pat', 'patricia'), true, 'a short form of a name');
select is(import_same_first_name('Tom', 'Jane'), false, 'another name');
select is(import_same_first_name('', 'Jane'), false, 'a missing name fits only a missing name');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
insert into import_batches (id, source) values ('00000000-0000-0000-0000-00000000e501', 'Generic CSV');
insert into import_rows (batch_id, row_no, kind, data) values
  -- 1, 2: one name, two UPCs
  ('00000000-0000-0000-0000-00000000e501', 1, 'product', '{"category": "pgTAP Bags", "name": "pgTAP Grip", "barcode": "444444444448", "qty": "5"}'),
  ('00000000-0000-0000-0000-00000000e501', 2, 'product', '{"category": "pgTAP Bags", "name": "pgTAP Grip", "barcode": "555555555555", "qty": "3"}'),
  -- 3: the name of a product here that has another UPC
  ('00000000-0000-0000-0000-00000000e501', 3, 'product', '{"category": "pgTAP Bags", "brand": "Head", "name": "pgTAP Coded", "barcode": "666666666662", "qty": "1"}'),
  -- 4: its SKU, with another UPC
  ('00000000-0000-0000-0000-00000000e501', 4, 'product', '{"category": "pgTAP Bags", "brand": "Head", "name": "pgTAP Coded", "sku": "SKU-1", "barcode": "777777777779"}'),
  -- 5: a name two products share
  ('00000000-0000-0000-0000-00000000e501', 5, 'product', '{"category": "pgTAP Bags", "brand": "Head", "name": "pgTAP Twin", "price": "9"}'),
  -- 6: a product made by hand, its fields as text in the file
  ('00000000-0000-0000-0000-00000000e501', 6, 'product',
   '{"category": "pgTAP Bags", "brand": "Head", "name": "pgTAP Tour Bag", "price": "85", "attributes": {"capacity": "6.0", "wheels": "Yes"}}'),
  -- 7: neither yes nor no
  ('00000000-0000-0000-0000-00000000e501', 7, 'product', '{"category": "pgTAP Bags", "name": "pgTAP Odd", "attributes": {"wheels": "two"}}'),
  -- 8: a new vendor for a product that has none
  ('00000000-0000-0000-0000-00000000e501', 8, 'product', '{"category": "pgTAP Bags", "brand": "Head", "name": "pgTAP No Vendor", "vendor": "pgTAP New Vendor"}'),
  -- 9: a demo of something not tracked one by one
  ('00000000-0000-0000-0000-00000000e501', 9, 'product', '{"category": "pgTAP Bags", "name": "pgTAP Demo Bag", "qty": "1", "frame_status": "demo"}'),
  -- 10, 11, 12: too big
  ('00000000-0000-0000-0000-00000000e501', 10, 'product', '{"category": "pgTAP Bags", "name": "pgTAP Big", "price": "99999999999"}'),
  ('00000000-0000-0000-0000-00000000e501', 11, 'product', '{"category": "pgTAP Bags", "name": "pgTAP Many", "qty": "4000000000"}'),
  ('00000000-0000-0000-0000-00000000e501', 12, 'product', '{"category": "pgTAP Racquets", "name": "pgTAP Frames", "qty": "500000"}'),
  -- 13: a new product with typed fields
  ('00000000-0000-0000-0000-00000000e501', 13, 'product',
   '{"category": "pgTAP Bags", "name": "pgTAP Typed", "attributes": {"capacity": "12", "wheels": "no"}}');
select lives_ok($$ select preview_import('00000000-0000-0000-0000-00000000e501') $$, 'huge numbers don''t stop the preview');
create temp table r as select row_no, action, message from import_rows where batch_id = '00000000-0000-0000-0000-00000000e501';
select is((select action from r where row_no = 1), 'new', 'the first of two UPCs is new');
select is((select action || ': ' || message from r where row_no = 2),
          'new: New product · 3 on hand · same name as a product here, but a different UPC or SKU', 'so is the second, and it says why');
select is((select action from r where row_no = 3), 'new', 'a product here with another UPC isn''t matched by name');
select is((select message from r where row_no = 4), 'SKU SKU-1 is Head pgTAP Coded, which has UPC 111111111117, not 777777777779',
          'a SKU with another UPC is a problem');
select is((select message from r where row_no = 5), 'More than one product here has this name: add a column with the UPC or SKU',
          'a shared name is a problem');
select is((select message from r where row_no = 6), 'Update: price 80.00 → 85', 'a product made by hand is found by its fields');
select is((select message from r where row_no = 7), 'wheels isn''t yes or no: "two"', 'a yes/no must be one');
select is((select message from r where row_no = 8), 'Update: vendor pgTAP New Vendor', 'a new vendor is a change');
select is((select message from r where row_no = 9), 'pgTAP Bags aren''t tracked one by one, so they can''t be demos', 'no demos there');
select is((select message from r where row_no = 10), 'A price, cost, quantity or reorder point is too big: check the column', 'a price too big');
select is((select message from r where row_no = 11), 'A price, cost, quantity or reorder point is too big: check the column', 'a quantity too big');
select is((select message from r where row_no = 12), 'More than 1,000 frames on one row: check the quantity column', 'too many frames');
select lives_ok($$ select post_import('00000000-0000-0000-0000-00000000e501', true) $$, 'posted without the problems');
select is((select string_agg(p.barcode || ':' || trim_scale(s.on_hand), ', ' order by p.barcode)
             from products p join product_stock s on s.product_id = p.id where p.name = 'pgTAP Grip'),
          '444444444448:5, 555555555555:3', 'both products have their own UPC and stock');
select is((select barcode from products where id = '00000000-0000-0000-0000-00000000bb02'), '111111111117', 'a UPC is never replaced');
select is((select v.name from products p join vendors v on v.id = p.vendor_id where p.id = '00000000-0000-0000-0000-00000000bb05'),
          'pgTAP New Vendor', 'the new vendor is set');
select is((select attributes from products where name = 'pgTAP Typed'), '{"capacity": 12, "wheels": false}'::jsonb,
          'fields are saved as the product page saves them');

-- A demo out with a customer still counts; a smaller count takes none away.
select tests.clear_authentication();
insert into product_units (product_id, status) values ('00000000-0000-0000-0000-0000000000b2', 'demo'), ('00000000-0000-0000-0000-0000000000b2', 'assigned');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
insert into import_batches (id, source) values ('00000000-0000-0000-0000-00000000e502', 'Generic CSV'), ('00000000-0000-0000-0000-00000000e503', 'Generic CSV');
insert into import_rows (batch_id, row_no, kind, data) values
  ('00000000-0000-0000-0000-00000000e502', 1, 'product',
   '{"category": "pgTAP Racquets", "brand": "TestBrand", "name": "Test Racquet 100", "qty": "2", "frame_status": "demo"}'),
  ('00000000-0000-0000-0000-00000000e503', 1, 'product',
   '{"category": "pgTAP Racquets", "brand": "TestBrand", "name": "Test Racquet 100", "qty": "1", "frame_status": "demo"}');
select is(post_import('00000000-0000-0000-0000-00000000e502'), '{"new": 0, "update": 0, "skip": 1, "error": 0}'::jsonb, 'a demo on loan isn''t added again');
select is(post_import('00000000-0000-0000-0000-00000000e503'), '{"new": 0, "update": 0, "skip": 1, "error": 0}'::jsonb, 'a smaller count changes nothing');
select is((select count(*)::int from product_units where product_id = '00000000-0000-0000-0000-0000000000b2'), 2, 'still 2 frames');

-- Customers.
insert into import_batches (id, source) values ('00000000-0000-0000-0000-00000000e504', 'Generic CSV');
insert into import_rows (batch_id, row_no, kind, data) values
  -- 1, 2: Pat's phone, another person (another last name; another first name)
  ('00000000-0000-0000-0000-00000000e504', 1, 'customer',
   '{"first_name": "Pat", "last_name": "pgTAP-A", "phone": "225 555 0100", "store_credit": "8", "tax_exempt_id": "TX-1"}'),
  ('00000000-0000-0000-0000-00000000e504', 2, 'customer', '{"first_name": "Tom", "last_name": "Tester", "phone": "225 555 0100", "store_credit": "5"}'),
  -- 3: Pat's email, another first name
  ('00000000-0000-0000-0000-00000000e504', 3, 'customer', '{"first_name": "Jane", "last_name": "Tester", "email": "PAT@test.local"}'),
  -- 4: Pat, tax exempt in the file only
  ('00000000-0000-0000-0000-00000000e504', 4, 'customer', '{"first_name": "Patricia", "last_name": "Tester", "email": "pat@test.local", "tax_exempt_id": "TX-9"}'),
  -- 5: long notes
  ('00000000-0000-0000-0000-00000000e504', 5, 'customer', jsonb_build_object('last_name', 'pgTAP-B', 'player_notes', repeat('x', 501)));
select lives_ok($$ select preview_import('00000000-0000-0000-0000-00000000e504') $$, 'customers are checked');
create temp table c as select row_no, action, message from import_rows where batch_id = '00000000-0000-0000-0000-00000000e504';
select is((select message from c where row_no = 1), 'New customer · tax exempt · $8.00 store credit · same phone as Pat Tester, added separately',
          'a shared phone with another last name is another customer');
select is((select action from c where row_no = 2), 'new', 'so is another first name');
select is((select message from c where row_no = 3), 'PAT@test.local is already Pat Tester''s email: fix the name or leave the email blank',
          'an email that''s someone else''s is a problem');
select is((select action || ': ' || message from c where row_no = 4),
          'skip: Already here (Pat Tester), no changes · tax exemption not changed: set it on their page', 'an exemption is never turned on');
select is((select message from c where row_no = 5), 'The notes are longer than 500 characters', 'notes too long');
select lives_ok($$ select post_import('00000000-0000-0000-0000-00000000e504', true) $$, 'customers are posted');
select is((select balance from customer_store_credit s join customers c on c.id = s.customer_id where c.first_name = 'Tom' and c.last_name = 'Tester'),
          5.00, 'the other person keeps their store credit');
select is((select tax_exempt from customers where id = '00000000-0000-0000-0000-0000000000c1'), false, 'Pat isn''t made tax exempt');

-- The phone index doesn't stop staff adding or changing customers.
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select lives_ok($$ insert into customers (first_name, last_name, phone_number) values ('Sam', 'pgTAP-S', '225-555-0155') $$,
                'staff can still add a customer');

select * from finish();
rollback;
