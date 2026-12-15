-- The preview is a trial run of the import (0147).
begin;
\ir helpers/setup.psql

select plan(36);

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
insert into import_batches (id, source) values ('00000000-0000-0000-0000-00000000e601', 'Generic CSV');
insert into import_rows (batch_id, row_no, kind, data) values
  ('00000000-0000-0000-0000-00000000e601', 1, 'product', '{"category": "Strings", "name": "pgTAP One", "sku": "S-1", "barcode": "444444444448", "qty": "2"}'),
  -- 2: its SKU with another UPC
  ('00000000-0000-0000-0000-00000000e601', 2, 'product', '{"category": "Strings", "name": "pgTAP Two", "sku": "S-1", "barcode": "555555555555"}'),
  -- 3: no codes, the same name
  ('00000000-0000-0000-0000-00000000e601', 3, 'product', '{"category": "Strings", "name": "pgTAP ONE", "qty": "4"}'),
  -- 4: a frame barcode that's row 1's UPC
  ('00000000-0000-0000-0000-00000000e601', 4, 'product', '{"category": "pgTAP Racquets", "name": "pgTAP Frame A", "frame_barcode": "444444444448"}'),
  -- 5–7: one frame barcode on two racquets, then a second frame of the first
  ('00000000-0000-0000-0000-00000000e601', 5, 'product', '{"category": "pgTAP Racquets", "name": "pgTAP Frame B", "frame_barcode": "FR-1"}'),
  ('00000000-0000-0000-0000-00000000e601', 6, 'product', '{"category": "pgTAP Racquets", "name": "pgTAP Frame C", "frame_barcode": "FR-1"}'),
  ('00000000-0000-0000-0000-00000000e601', 7, 'product', '{"category": "pgTAP Racquets", "name": "pgTAP Frame B", "frame_barcode": "FR-2"}'),
  -- 8: Ann, with store credit and a gift card
  ('00000000-0000-0000-0000-00000000e601', 8, 'customer', '{"first_name": "Ann", "last_name": "pgTAP-K", "email": "ann@pgtap.test", "phone": "225-555-0171", "store_credit": "10", "gift_card_code": "GC-PG-1", "gift_card_balance": "20"}'),
  -- 9: Ann by phone only
  ('00000000-0000-0000-0000-00000000e601', 9, 'customer', '{"first_name": "Ann", "last_name": "pgTAP-K", "phone": "(225) 555-0171", "store_credit": "7"}'),
  -- 10: her card on someone else
  ('00000000-0000-0000-0000-00000000e601', 10, 'customer', '{"first_name": "Bo", "last_name": "pgTAP-K", "gift_card_code": "GC-PG-1", "gift_card_balance": "15"}'),
  -- 11, 12: a racquet tag twice; a tag that's the gift card's code
  ('00000000-0000-0000-0000-00000000e601', 11, 'customer', '{"first_name": "Cy", "last_name": "pgTAP-K", "racquet_model": "X", "racquet_barcode": "TAG-1"}'),
  ('00000000-0000-0000-0000-00000000e601', 12, 'customer', '{"first_name": "Di", "last_name": "pgTAP-K", "racquet_model": "X", "racquet_barcode": "TAG-1"}'),
  ('00000000-0000-0000-0000-00000000e601', 13, 'customer', '{"first_name": "Ed", "last_name": "pgTAP-K", "racquet_model": "X", "racquet_barcode": "GC-PG-1"}');

create temp table before as select (select count(*) from products) p, (select count(*) from customers) c, (select count(*) from gift_cards) g,
                                   (select count(*) from product_units) u, (select count(*) from inventory_txns) t;
select is(preview_import('00000000-0000-0000-0000-00000000e601'), '{"new": 4, "update": 1, "skip": 0, "error": 8}'::jsonb, 'the trial run finds every clash');
create temp table r as select row_no, action, message, target_id from import_rows where batch_id = '00000000-0000-0000-0000-00000000e601';
select is((select message from r where row_no = 2), 'SKU S-1 is pgTAP One, which has UPC 444444444448, not 555555555555', 'one SKU, two UPCs');
select is((select message from r where row_no = 3), 'Same product as row 1', 'the same name without its codes');
select matches((select message from r where row_no = 4), '444444444448 is already the UPC of pgTAP One', 'a frame barcode that''s a UPC in the file');
select matches((select message from r where row_no = 6), 'FR-1 is already the barcode of a pgTAP Frame B unit', 'a frame barcode on two racquets');
select is((select message from r where row_no = 7), 'Another frame of row 5''s product', 'a second frame is fine');
select is((select message from r where row_no = 9), 'Same customer as row 8', 'a customer by email, then by phone');
select is((select message from r where row_no = 10), 'Gift card code GC-PG-1 is also on row 8', 'one gift card on two rows');
select matches((select message from r where row_no = 12), 'TAG-1 is already the tag on', 'a racquet tag twice');
select matches((select message from r where row_no = 13), 'GC-PG-1 is already a gift card', 'a tag that''s a gift card''s code');
select is((select count(*)::int from r where target_id is not null), 0, 'nothing the trial made is named');
select results_eq($$ select (select count(*) from products), (select count(*) from customers), (select count(*) from gift_cards),
                            (select count(*) from product_units), (select count(*) from inventory_txns) $$,
                  'select p, c, g, u, t from before', 'and nothing is left behind');

select is(post_import('00000000-0000-0000-0000-00000000e601', true), '{"new": 4, "update": 1, "skip": 0, "error": 8}'::jsonb,
          'posting says the same as the preview');
select is((select balance from customer_store_credit s join customers c on c.id = s.customer_id where c.first_name = 'Ann' and c.last_name = 'pgTAP-K'),
          10.00, 'Ann''s store credit');
select is((select balance from gift_card_balance where code = 'GC-PG-1'), 20.00, 'and her gift card');
select is((select string_agg(distinct data::text || coalesce(message, ''), ',') from import_rows
            where batch_id = '00000000-0000-0000-0000-00000000e601' and kind = 'customer'), '{}', 'customers'' details are cleared');
select is((select data ->> 'name' from import_rows where batch_id = '00000000-0000-0000-0000-00000000e601' and row_no = 1), 'pgTAP One', 'product rows are kept');

-- Codes given to products already here clash too (their trial is undone row by row).
select tests.clear_authentication();
insert into products (id, category_id, name) select '00000000-0000-0000-0000-00000000bb11', id, 'pgTAP Uncoded' from categories where name = 'Strings';
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
insert into import_batches (id, source) values ('00000000-0000-0000-0000-00000000e602', 'Generic CSV');
insert into import_rows (batch_id, row_no, kind, data) values
  ('00000000-0000-0000-0000-00000000e602', 1, 'product', '{"category": "Strings", "name": "pgTAP Uncoded", "barcode": "888888888886"}'),
  ('00000000-0000-0000-0000-00000000e602', 2, 'product', '{"category": "Strings", "name": "pgTAP Other", "barcode": "888888888886"}');
select is(preview_import('00000000-0000-0000-0000-00000000e602'), '{"new": 0, "update": 1, "skip": 0, "error": 1}'::jsonb, 'the preview sees it');
select is((select message from import_rows where batch_id = '00000000-0000-0000-0000-00000000e602' and row_no = 2), 'UPC 888888888886 is also on row 1', 'and names the row');
select is((select barcode from products where id = '00000000-0000-0000-0000-00000000bb11'), null, 'the product isn''t changed by a preview');
select throws_like($$ select post_import('00000000-0000-0000-0000-00000000e602') $$, '1 row of this import can''t be brought in%', 'posting stops on it');
select is((select barcode from products where id = '00000000-0000-0000-0000-00000000bb11'), null, 'changing nothing');

-- A new field for a category that isn't there is caught by the preview.
insert into import_batches (id, source, new_attributes) values
  ('00000000-0000-0000-0000-00000000e603', 'Generic CSV', '[{"category": "pgTAP Nowhere", "name": "size", "value_type": "text"}]');
select throws_like($$ select preview_import('00000000-0000-0000-0000-00000000e603') $$, '%pgTAP Nowhere%', 'a field for no category');

-- A file that didn't fully arrive, then did.
insert into import_batches (id, source, row_count) values ('00000000-0000-0000-0000-00000000e604', 'Generic CSV', 2);
insert into import_rows (batch_id, row_no, kind, data) values
  ('00000000-0000-0000-0000-00000000e604', 1, 'customer', '{"first_name": "Flo", "last_name": "pgTAP-K", "email": "flo@pgtap.test"}');
select throws_like($$ select preview_import('00000000-0000-0000-0000-00000000e604') $$, 'Only 1 of the file''s 2 rows arrived%', 'part of a file can''t be checked');
select throws_like($$ select post_import('00000000-0000-0000-0000-00000000e604', true) $$, 'Only 1 of the file''s 2 rows arrived%', 'or posted');
select lives_ok($$ insert into import_rows (batch_id, row_no, kind, data) values
  ('00000000-0000-0000-0000-00000000e604', 2, 'customer', '{"last_name": "pgTAP-L"}') $$, 'the rest arrives');
select lives_ok($$ select preview_import('00000000-0000-0000-0000-00000000e604') $$, 'now it can be');
select throws_like($$ update import_batches set summary = '{}' where id = '00000000-0000-0000-0000-00000000e604' $$, '%permission denied%', 'the totals can''t be changed by hand');
select throws_like($$ update import_rows set action = 'new' $$, '%permission denied%', 'nor what a row does');

-- Cancelling clears details, and rows can't be added by anyone afterwards.
select lives_ok($$ select cancel_import('00000000-0000-0000-0000-00000000e604') $$, 'cancelled');
select is((select string_agg(distinct data::text || coalesce(message, ''), ',') from import_rows
            where batch_id = '00000000-0000-0000-0000-00000000e604'), '{}', 'its customers'' details are cleared');
select throws_like($$ select post_import('00000000-0000-0000-0000-00000000e604') $$, '%already cancelled%', 'it can''t be posted');
select tests.clear_authentication();
select throws_like($$ insert into import_rows (batch_id, row_no, kind, data) values ('00000000-0000-0000-0000-00000000e604', 3, 'customer', '{}') $$,
                   '%already posted or cancelled%', 'a late piece of the file is refused');

-- The Strings category stays (0148); others can be renamed.
select throws_like($$ update categories set name = 'String' where name = 'Strings' $$, 'String jobs use the Strings category%', 'Strings can''t be renamed');
select throws_like($$ delete from categories where name = 'Strings' $$, 'String jobs use the Strings category%', 'or deleted');

select lives_ok($$ update categories set name = 'pgTAP Grips' where name = 'Grips' $$, 'any other category can be renamed');

select * from finish();
rollback;
