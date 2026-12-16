-- Staged imports and their preview (0142).
begin;
\ir helpers/setup.psql

select plan(35);

-- Fixture catalog: the test string (UPC 012345678905, 10 on hand, Strings with
-- color + gauge), the test racquet (pgTAP Racquets, serialized, UPC 098765432109).
create temp table before as select (select count(*) from products) as products;
grant select on before to authenticated;

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select throws_like($$ insert into import_batches (source) values ('Generic CSV') $$,
                   '%row-level security%', 'staff can''t start an import');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select lives_ok($$
  insert into import_batches (id, source, file_name, new_categories, new_attributes) values
    ('00000000-0000-0000-0000-00000000e101', 'AdvantageServer', 'strings.csv',
     '[{"name": "Clothing", "serialized": false}]',
     '[{"category": "Strings", "name": "restringing_price", "value_type": "number"},
       {"category": "Clothing", "name": "size", "value_type": "enum"}]') $$,
  'an admin starts an import');
select ok((select number >= 1001 from import_batches where id = '00000000-0000-0000-0000-00000000e101'),
          'imports are numbered from IMP-1001');
select is((select created_by from import_batches where id = '00000000-0000-0000-0000-00000000e101'),
          '00000000-0000-0000-0000-0000000000a2'::uuid, 'who started it is kept');

insert into import_rows (batch_id, row_no, kind, data) values
  -- 1: new string, 6 on hand, a new color and a new field
  ('00000000-0000-0000-0000-00000000e101', 1, 'product',
   '{"category": "Strings", "brand": "Babolat", "name": "RPM Blast", "price": "$22.00", "cost": "11", "qty": "6",
     "attributes": {"color": "Black", "gauge": "16", "restringing_price": "42"}}'),
  -- 2: the fixture string by UPC: new price, file stock ignored
  ('00000000-0000-0000-0000-00000000e101', 2, 'product',
   '{"category": "Strings", "name": "Whatever", "barcode": "012345678905", "price": "21.00", "qty": "4"}'),
  -- 3: the fixture string again, by name
  ('00000000-0000-0000-0000-00000000e101', 3, 'product',
   '{"category": "Strings", "name": "Test String 16", "brand": "TestBrand", "attributes": {"color": "Natural", "gauge": "16"}, "price": "20"}'),
  -- 4: same product as row 1
  ('00000000-0000-0000-0000-00000000e101', 4, 'product',
   '{"category": "Strings", "brand": "babolat", "name": "rpm blast", "attributes": {"color": "Black", "gauge": "16", "restringing_price": "42"}}'),
  -- 5: not a number
  ('00000000-0000-0000-0000-00000000e101', 5, 'product', '{"category": "Strings", "name": "X", "price": "about 3"}'),
  -- 6: unknown category
  ('00000000-0000-0000-0000-00000000e101', 6, 'product', '{"category": "Pickleball", "name": "Paddle"}'),
  -- 7: a field the category doesn't have
  ('00000000-0000-0000-0000-00000000e101', 7, 'product', '{"category": "Strings", "name": "Y", "attributes": {"tension": "55"}}'),
  -- 8: a UPC already on a racquet
  ('00000000-0000-0000-0000-00000000e101', 8, 'product', '{"category": "Strings", "name": "Z", "barcode": "098765432109"}'),
  -- 9: a new category from the batch
  ('00000000-0000-0000-0000-00000000e101', 9, 'product',
   '{"category": "Clothing", "brand": "Nike", "name": "Polo", "price": "45", "qty": "2", "attributes": {"size": "M"}}'),
  -- 10: three new frames of a new racquet
  ('00000000-0000-0000-0000-00000000e101', 10, 'product',
   '{"category": "pgTAP Racquets", "brand": "Head", "name": "Speed MP", "price": "249", "qty": "3"}'),
  -- 11, 12: two barcoded frames of one new racquet, the second a demo
  ('00000000-0000-0000-0000-00000000e101', 11, 'product',
   '{"category": "pgTAP Racquets", "brand": "Wilson", "name": "Blade 98", "price": "269", "frame_barcode": "F-1001"}'),
  ('00000000-0000-0000-0000-00000000e101', 12, 'product',
   '{"category": "pgTAP Racquets", "brand": "Wilson", "name": "Blade 98", "price": "269", "frame_barcode": "F-1002", "frame_status": "demo"}'),
  -- 13: half a racquet
  ('00000000-0000-0000-0000-00000000e101', 13, 'product', '{"category": "pgTAP Racquets", "name": "Half", "qty": "1.5"}'),
  -- 14: a frame barcode on strings
  ('00000000-0000-0000-0000-00000000e101', 14, 'product', '{"category": "Strings", "name": "W", "frame_barcode": "F-9"}'),
  -- 15: sub-cent price
  ('00000000-0000-0000-0000-00000000e101', 15, 'product', '{"category": "Strings", "name": "V", "price": "1.005"}'),
  -- 16: no name
  ('00000000-0000-0000-0000-00000000e101', 16, 'product', '{"category": "Strings", "price": "1"}');

select is(preview_import('00000000-0000-0000-0000-00000000e101'),
          '{"new": 4, "update": 2, "skip": 0, "error": 10}'::jsonb, 'the preview totals each action');

create temp table r as select row_no, action, message, target_id from import_rows
 where batch_id = '00000000-0000-0000-0000-00000000e101';

select is((select message from r where row_no = 1), 'New product · 6 on hand', 'an unknown product is new, with its stock');
select is((select action || ': ' || message from r where row_no = 2),
          'update: Update: price 20.00 → 21.00 · stock stays at 10 (file: 4); correct it with a stock count',
          'a UPC match updates the price and never adds stock already here');
select is((select target_id from r where row_no = 2), '00000000-0000-0000-0000-0000000000b1'::uuid, '... and names the product');
select is((select message from r where row_no = 3), 'Same product as row 2', 'a row by name for a product an earlier row has by UPC');
select is((select message from r where row_no = 4), 'Same product as row 1', 'the same product twice in one file is caught');
select is((select message from r where row_no = 5), 'Not a number: price "about 3"', 'a price that isn''t a number');
select is((select message from r where row_no = 6), 'Category "Pickleball" isn''t set up: choose one of yours or add it', 'an unknown category');
select is((select message from r where row_no = 7), 'Strings has no field "tension"', 'a field the category doesn''t have');
select is((select message from r where row_no = 8), 'UPC 098765432109 is TestBrand Test Racquet 100 in pgTAP Racquets, not Strings',
          'a UPC on a product in another category is a mix-up');
select is((select message from r where row_no = 9), 'New product · 2 on hand · in the new category Clothing · adds "M" to size',
          'a new category and field from the batch, with a new dropdown choice');
select is((select message from r where row_no = 10), 'New product · 3 frames', 'a quantity of racquets becomes frames');
select is((select message from r where row_no = 11), 'New product · 1 frame', 'a barcoded frame');
select is((select action || ': ' || message from r where row_no = 12), 'update: Another frame of row 11''s product',
          'a second frame of the same racquet is no duplicate');
select is((select message from r where row_no = 13), 'pgTAP Racquets are counted one by one: the quantity must be a whole number', 'no half racquets');
select is((select message from r where row_no = 14), 'Strings aren''t tracked one by one, so they have no frame barcodes', 'frames only where tracked');
select is((select message from r where row_no = 15), 'Price and cost must be in whole cents', 'whole cents');
select is((select message from r where row_no = 16), 'No product name', 'a name is needed');
select is((select summary from import_batches where id = '00000000-0000-0000-0000-00000000e101'),
          '{"new": 4, "update": 2, "skip": 0, "error": 10}'::jsonb, 'the totals are kept on the batch');

-- A required field binds a new product only.
insert into import_rows (batch_id, row_no, kind, data) values
  ('00000000-0000-0000-0000-00000000e101', 17, 'product', '{"category": "Shoes", "brand": "Asics", "name": "Gel"}');
select ok(preview_import('00000000-0000-0000-0000-00000000e101') is not null, 'the preview runs again');
select is((select message from import_rows where batch_id = '00000000-0000-0000-0000-00000000e101' and row_no = 17),
          'Shoes needs size', 'a new product needs the category''s required fields');

-- Staff can't preview or cancel; nothing changes in the catalog.
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select throws_like($$ select preview_import('00000000-0000-0000-0000-00000000e101') $$, '%Only admins%', 'staff can''t preview');
select throws_like($$ select cancel_import('00000000-0000-0000-0000-00000000e101') $$, '%Only admins%', 'or cancel');
select is((select count(*)::int from import_rows), 0, 'staff can''t see import rows');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select is((select count(*) from products), (select products from before), 'the preview creates nothing');
select is((select sell_price from products where id = '00000000-0000-0000-0000-0000000000b1'), 20.00, 'and changes nothing');

-- Cancelling closes the batch for good.
select lives_ok($$ select cancel_import('00000000-0000-0000-0000-00000000e101') $$, 'an admin cancels the import');
select throws_like($$ select preview_import('00000000-0000-0000-0000-00000000e101') $$, '%is already cancelled%',
                   'a cancelled import can''t be checked again');
select throws_like($$ insert into import_rows (batch_id, row_no, kind, data)
                      values ('00000000-0000-0000-0000-00000000e101', 99, 'product', '{}') $$,
                   '%row-level security%', 'or have rows added');

-- Saved column choices: one per source and file layout.
select lives_ok($$ insert into import_mappings (source, headers_key, mapping) values ('AdvantageServer', 'manufacturer|model', '{"Model": "name"}') $$,
                'an admin saves column choices');
select throws_like($$ insert into import_mappings (source, headers_key, mapping) values ('AdvantageServer', 'manufacturer|model', '{}') $$,
                   '%import_mappings_source_headers_key_key%', 'one set per source and layout');

select * from finish();
rollback;
