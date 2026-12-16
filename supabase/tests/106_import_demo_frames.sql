-- Demo racquets in an import (0145).
begin;
\ir helpers/setup.psql

select plan(7);

-- The fixture racquet (pgTAP Racquets, serialized) has no frames.
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
insert into import_batches (id, source) values ('00000000-0000-0000-0000-00000000e401', 'AdvantageServer');
insert into import_rows (batch_id, row_no, kind, data) values
  ('00000000-0000-0000-0000-00000000e401', 1, 'product',
   '{"category": "pgTAP Racquets", "brand": "TestBrand", "name": "Test Racquet 100", "qty": "2", "frame_status": "demo"}'),
  ('00000000-0000-0000-0000-00000000e401', 2, 'product',
   '{"category": "pgTAP Racquets", "brand": "Yonex", "name": "pgTAP Ezone", "price": "229", "qty": "2", "frame_status": "demo"}');
select preview_import('00000000-0000-0000-0000-00000000e401');
select is((select message from import_rows where batch_id = '00000000-0000-0000-0000-00000000e401' and row_no = 1),
          'Update: adds 2 demo frames', 'a racquet already here gets its demo frames');
select is((select message from import_rows where batch_id = '00000000-0000-0000-0000-00000000e401' and row_no = 2),
          'New product · 2 frames (demo)', 'a new racquet''s demo frames');
select lives_ok($$ select post_import('00000000-0000-0000-0000-00000000e401') $$, 'posted');
select is((select count(*)::int from product_units where product_id = '00000000-0000-0000-0000-0000000000b2' and status = 'demo'), 2,
          'the existing racquet has 2 demo frames');
select is((select count(*)::int from product_units u join products p on p.id = u.product_id
            where p.name = 'pgTAP Ezone' and u.status = 'demo'), 2, 'the new racquet''s frames are demos');

-- The same list again, with one more demo of the first racquet.
insert into import_batches (id, source) values ('00000000-0000-0000-0000-00000000e402', 'AdvantageServer');
insert into import_rows (batch_id, row_no, kind, data) values
  ('00000000-0000-0000-0000-00000000e402', 1, 'product',
   '{"category": "pgTAP Racquets", "brand": "TestBrand", "name": "Test Racquet 100", "qty": "3", "frame_status": "demo"}'),
  ('00000000-0000-0000-0000-00000000e402', 2, 'product',
   '{"category": "pgTAP Racquets", "brand": "Yonex", "name": "pgTAP Ezone", "price": "229", "qty": "2", "frame_status": "demo"}');
select is(post_import('00000000-0000-0000-0000-00000000e402'), '{"new": 0, "update": 1, "skip": 1, "error": 0}'::jsonb,
          'demos are brought up to the file''s count');
select is((select count(*)::int from product_units where status = 'demo'
             and product_id in ('00000000-0000-0000-0000-0000000000b2', (select id from products where name = 'pgTAP Ezone'))), 5,
          'never past it: 3 and 2');

select * from finish();
rollback;
