-- Posting a checked import (0143).
begin;
\ir helpers/setup.psql

select plan(26);

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
insert into import_batches (id, source, new_categories, new_attributes) values
  ('00000000-0000-0000-0000-00000000e201', 'AdvantageServer',
   '[{"name": "pgTAP Clothing", "serialized": false}]',
   '[{"category": "Strings", "name": "restringing_price", "value_type": "number"},
     {"category": "pgTAP Clothing", "name": "size", "value_type": "enum"}]');
insert into import_rows (batch_id, row_no, kind, data) values
  ('00000000-0000-0000-0000-00000000e201', 1, 'product',
   '{"category": "Strings", "brand": "Babolat", "name": "pgTAP Blast", "price": "22.00", "cost": "11", "qty": "6",
     "vendor": "pgTAP Vendor", "attributes": {"color": "Black", "gauge": "16", "restringing_price": "42"}}'),
  ('00000000-0000-0000-0000-00000000e201', 2, 'product',
   '{"category": "Strings", "name": "Whatever", "barcode": "012345678905", "price": "21.00", "qty": "4"}'),
  ('00000000-0000-0000-0000-00000000e201', 3, 'product',
   '{"category": "pgTAP Clothing", "brand": "Nike", "name": "pgTAP Polo", "price": "45", "qty": "2", "attributes": {"size": "M"}}'),
  ('00000000-0000-0000-0000-00000000e201', 4, 'product',
   '{"category": "pgTAP Racquets", "brand": "Head", "name": "pgTAP Speed", "price": "249", "qty": "3"}'),
  ('00000000-0000-0000-0000-00000000e201', 5, 'product',
   '{"category": "pgTAP Racquets", "brand": "Wilson", "name": "pgTAP Blade", "price": "269", "frame_barcode": "F-1001"}'),
  ('00000000-0000-0000-0000-00000000e201', 6, 'product',
   '{"category": "pgTAP Racquets", "brand": "Wilson", "name": "pgTAP Blade", "price": "269", "frame_barcode": "F-1002", "frame_status": "demo"}'),
  ('00000000-0000-0000-0000-00000000e201', 7, 'product', '{"category": "Strings", "name": "Broken", "price": "abc"}');

-- Rows with errors stop the post unless they're left out.
select throws_like($$ select post_import('00000000-0000-0000-0000-00000000e201') $$,
                   '1 row of this import can''t be brought in%', 'an error row stops the post');
select is((select status from import_batches where id = '00000000-0000-0000-0000-00000000e201'), 'staged', 'and nothing is posted');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select throws_like($$ select post_import('00000000-0000-0000-0000-00000000e201', true) $$, '%Only admins%', 'staff can''t post');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select is(post_import('00000000-0000-0000-0000-00000000e201', true),
          '{"new": 4, "update": 2, "skip": 0, "error": 1}'::jsonb, 'an admin posts, leaving the error out');
select is((select status from import_batches where id = '00000000-0000-0000-0000-00000000e201'), 'posted', 'the batch is posted');
select is((select posted_by from import_batches where id = '00000000-0000-0000-0000-00000000e201'),
          '00000000-0000-0000-0000-0000000000a2'::uuid, 'with who posted it');

-- New categories and fields, and a new dropdown choice.
select is((select serialized_default from categories where name = 'pgTAP Clothing'), false, 'the new category is added');
select is((select value_type from attribute_defs a join categories c on c.id = a.category_id
            where c.name = 'Strings' and a.name = 'restringing_price'), 'number', 'a new field is added to a category');
select is((select enum_values from attribute_defs a join categories c on c.id = a.category_id
            where c.name = 'pgTAP Clothing' and a.name = 'size'), '["M"]'::jsonb, 'the row''s choice is added to a new dropdown');

-- Row 1: a new string with its vendor and stock at cost.
select is((select sell_price || ' / ' || cost from products where name = 'pgTAP Blast'), '22.00 / 11.00', 'the new product has its price and cost');
select is((select v.name from products p join vendors v on v.id = p.vendor_id where p.name = 'pgTAP Blast'), 'pgTAP Vendor',
          'a vendor that''s new is added');
select is((select on_hand from product_stock s join products p on p.id = s.product_id where p.name = 'pgTAP Blast'), 6.000,
          'its stock is received');
select is((select t.note || ' @ ' || t.unit_cost from inventory_txns t join products p on p.id = t.product_id where p.name = 'pgTAP Blast'),
          'Import IMP-' || (select number from import_batches where id = '00000000-0000-0000-0000-00000000e201') || ' @ 11.00',
          'as a receipt named after the import, at the file''s cost');
select is((select target_id from import_rows where batch_id = '00000000-0000-0000-0000-00000000e201' and row_no = 1),
          (select id from products where name = 'pgTAP Blast'), 'the row names the product it made');

-- Row 2: an update leaves stock alone.
select is((select sell_price from products where id = '00000000-0000-0000-0000-0000000000b1'), 21.00, 'the matched product''s price is updated');
select is((select on_hand from product_stock where product_id = '00000000-0000-0000-0000-0000000000b1'), 10.000,
          'its stock isn''t added to');

-- Rows 4–6: racquet frames.
select is((select count(*)::int from product_units u join products p on p.id = u.product_id
            where p.name = 'pgTAP Speed' and u.status = 'in_stock' and u.barcode is null), 3,
          'a racquet''s quantity becomes frames without barcodes');
select is((select string_agg(u.barcode || ':' || u.status, ', ' order by u.barcode)
             from product_units u join products p on p.id = u.product_id where p.name = 'pgTAP Blade'),
          'F-1001:in_stock, F-1002:demo', 'barcoded frames join one product, a demo as a demo');
select is((select count(*)::int from products where name = 'pgTAP Blade'), 1, 'only one pgTAP Blade is made');
select is((select action from import_rows where batch_id = '00000000-0000-0000-0000-00000000e201' and row_no = 6), 'update',
          'the second frame is an update of the first row''s racquet');

-- Posting the same file again changes nothing.
create temp table counts as
  select (select count(*) from products) as products, (select count(*) from product_units) as units,
         (select count(*) from inventory_txns) as txns;
grant select on counts to authenticated;
insert into import_batches (id, source, new_categories, new_attributes)
select '00000000-0000-0000-0000-00000000e202', source, new_categories, new_attributes
  from import_batches where id = '00000000-0000-0000-0000-00000000e201';
insert into import_rows (batch_id, row_no, kind, data)
select '00000000-0000-0000-0000-00000000e202', row_no, kind, data
  from import_rows where batch_id = '00000000-0000-0000-0000-00000000e201' and row_no < 7;
select is(post_import('00000000-0000-0000-0000-00000000e202'),
          '{"new": 0, "update": 0, "skip": 6, "error": 0}'::jsonb, 'the same file again is all skips');
select is((select count(*) from products), (select products from counts), 'no product is added');
select is((select count(*) from product_units), (select units from counts), 'no frame is added');
select is((select count(*) from inventory_txns), (select txns from counts), 'no stock is added');

-- A posted batch is closed.
select throws_like($$ select post_import('00000000-0000-0000-0000-00000000e201', true) $$, '%is already posted%',
                   'a posted import can''t be posted twice');
select throws_like($$ select cancel_import('00000000-0000-0000-0000-00000000e201') $$, '%is already posted%',
                   'or cancelled');

select * from finish();
rollback;
