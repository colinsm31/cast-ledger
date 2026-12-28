-- Bringing in a store's stock (0163).
begin;
\ir helpers/setup.psql

select plan(16);

create function tests.eastside() returns uuid language sql as $$ select '00000000-0000-0000-0000-0000000000f2'::uuid $$;
create function tests.messages(p_batch uuid) returns text language sql as $$
  select string_agg(message, ' | ' order by row_no) from public.import_rows where batch_id = p_batch
$$;
create function tests.on_hand(p_product uuid, p_store uuid) returns numeric language sql as $$
  select trim_scale(on_hand) from public.location_stock where product_id = p_product and location_id = p_store
$$;
create function tests.product(p_name text) returns uuid language sql as $$ select id from public.products where name = p_name $$;
grant execute on all functions in schema tests to authenticated;

select tests.add_eastside();
insert into locations (id, name, is_active) values ('00000000-0000-0000-0000-0000000000f3', 'Old store', false);

-- The batch's store -------------------------------------------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select tests.at_store(tests.eastside());
insert into import_batches (id, source) values ('00000000-0000-0000-0000-00000000e501', 'AdvantageServer');
select is((select location_id from import_batches where id = '00000000-0000-0000-0000-00000000e501'), tests.eastside(),
          'a batch goes to this register''s store');
select tests.at_store(tests.main_store());
insert into import_batches (id, source, location_id)
values ('00000000-0000-0000-0000-00000000e502', 'AdvantageServer', tests.eastside());
select is((select location_id from import_batches where id = '00000000-0000-0000-0000-00000000e502'), tests.eastside(),
          'or to the store chosen');
select throws_ok($$ insert into import_batches (source, location_id) values ('AdvantageServer', '00000000-0000-0000-0000-0000000000f3') $$,
                 '42501', null, 'not to a store that isn''t in use');

-- Eastside's opening stock, posted from Main's register ------------------------------------------------
insert into import_rows (batch_id, row_no, kind, data) values
  ('00000000-0000-0000-0000-00000000e502', 1, 'product', '{"category": "Strings", "name": "Test String 16", "barcode": "012345678905", "qty": "6"}'),
  ('00000000-0000-0000-0000-00000000e502', 2, 'product', '{"category": "pgTAP Racquets", "name": "Test Racquet 100", "barcode": "098765432109", "qty": "2"}'),
  ('00000000-0000-0000-0000-00000000e502', 3, 'product', '{"category": "pgTAP Strings", "name": "pgTAP Overgrip", "price": "5", "qty": "4"}'),
  ('00000000-0000-0000-0000-00000000e502', 4, 'product',
   '{"category": "pgTAP Racquets", "brand": "Yonex", "name": "pgTAP Ezone", "price": "229", "frame_barcode": "EZ-1", "frame_status": "demo"}');
select preview_import('00000000-0000-0000-0000-00000000e502');
select is(tests.messages('00000000-0000-0000-0000-00000000e502'),
          'Update: 6 on hand at Eastside | Update: 2 frames at Eastside | New product · 4 on hand at Eastside | New product · 1 frame (demo) at Eastside',
          'products with no history at Eastside take the file''s quantity there');
select is(post_import('00000000-0000-0000-0000-00000000e502'), '{"new": 2, "update": 2, "skip": 0, "error": 0}'::jsonb, 'posted');
select is(tests.on_hand('00000000-0000-0000-0000-0000000000b1', tests.eastside()) || ' and ' ||
          tests.on_hand('00000000-0000-0000-0000-0000000000b1', tests.main_store()), '6 and 10',
          'the string''s 6 are at Eastside; Main keeps its 10');
select is((select count(*)::int from product_units where product_id = '00000000-0000-0000-0000-0000000000b2'
             and status = 'in_stock' and location_id = tests.eastside()), 2, 'the racquet''s 2 frames are at Eastside');
select is(tests.on_hand(tests.product('pgTAP Overgrip'), tests.eastside()) || ' and ' ||
          tests.on_hand(tests.product('pgTAP Overgrip'), tests.main_store()), '4 and 0', 'a new product''s stock is at Eastside');
select is((select status || ' at ' || (location_id = tests.eastside()) from product_units where barcode = 'EZ-1'),
          'demo at true', 'a demo frame is at Eastside');

-- Stock already at a store is never added to again --------------------------------------------------
insert into import_batches (id, source, location_id)
values ('00000000-0000-0000-0000-00000000e503', 'AdvantageServer', tests.eastside());
insert into import_rows (batch_id, row_no, kind, data) values
  ('00000000-0000-0000-0000-00000000e503', 1, 'product', '{"category": "Strings", "name": "Test String 16", "barcode": "012345678905", "qty": "9"}');
select preview_import('00000000-0000-0000-0000-00000000e503');
select is(tests.messages('00000000-0000-0000-0000-00000000e503'),
          'Already here, no changes · stock stays at 6 (file: 9); correct it with a stock count', 'the same file again changes nothing');
select is(post_import('00000000-0000-0000-0000-00000000e503') ->> 'skip', '1', 'it''s skipped');
select is(tests.on_hand('00000000-0000-0000-0000-0000000000b1', tests.eastside()), 6::numeric, 'Eastside still has 6');

insert into import_batches (id, source) values ('00000000-0000-0000-0000-00000000e504', 'AdvantageServer');
insert into import_rows (batch_id, row_no, kind, data) values
  ('00000000-0000-0000-0000-00000000e504', 1, 'product', '{"category": "Strings", "name": "Test String 16", "barcode": "012345678905", "qty": "3"}');
select preview_import('00000000-0000-0000-0000-00000000e504');
select is(tests.messages('00000000-0000-0000-0000-00000000e504'),
          'Already here, no changes · stock stays at 10 (file: 3); correct it with a stock count', 'nor at Main, which has its own history');

-- With one store, nothing changes ------------------------------------------------------------------
select tests.clear_authentication();
update locations set is_active = false where id = tests.eastside();
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select tests.at_store(null);
insert into import_batches (id, source) values ('00000000-0000-0000-0000-00000000e505', 'AdvantageServer');
insert into import_rows (batch_id, row_no, kind, data) values
  ('00000000-0000-0000-0000-00000000e505', 1, 'product', '{"category": "pgTAP Strings", "name": "pgTAP Overgrip", "qty": "2"}'),
  ('00000000-0000-0000-0000-00000000e505', 2, 'product', '{"category": "pgTAP Strings", "name": "pgTAP Towel", "price": "8", "qty": "5"}');
select preview_import('00000000-0000-0000-0000-00000000e505');
select is(tests.messages('00000000-0000-0000-0000-00000000e505'),
          'Already here, no changes · stock stays at 0 (file: 2); correct it with a stock count | New product · 5 on hand',
          'a product already here gets no stock, even with none at this store, and no store is named');
select is(post_import('00000000-0000-0000-0000-00000000e505'), '{"new": 1, "update": 0, "skip": 1, "error": 0}'::jsonb, 'posted');
select is(tests.on_hand(tests.product('pgTAP Overgrip'), tests.main_store()) || ' and ' ||
          tests.on_hand(tests.product('pgTAP Towel'), tests.main_store()), '0 and 5', 'only the new product has stock');

select * from finish();
rollback;
