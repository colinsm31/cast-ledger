-- Smaller import and setup fixes from the 6E code review (0149–0150).
begin;
\ir helpers/setup.psql

select plan(36);

select tests.clear_authentication();
select tests.create_staff('00000000-0000-0000-0000-0000000009a1', 'pending6e@test.local', 'pending');
-- Two categories that differ only in case, and one saved with spaces around it.
insert into categories (id, name) values
  ('00000000-0000-0000-0000-00000000ca91', 'pgTAP Socks'),
  ('00000000-0000-0000-0000-00000000ca92', 'pgtap socks'),
  ('00000000-0000-0000-0000-00000000ca93', ' pgTAP Towels ');
insert into products (id, category_id, name, sell_price, cost) values
  ('00000000-0000-0000-0000-00000000bb91', '00000000-0000-0000-0000-00000000ca91', 'pgTAP Crew', 10, 4);

select is(import_category_id('pgTAP Socks'), '00000000-0000-0000-0000-00000000ca91'::uuid, 'the category written exactly that way');
select is(import_category_id(' pgtap socks'), '00000000-0000-0000-0000-00000000ca92'::uuid, 'and its twin in another case');
select isnt(import_category_id('PGTAP SOCKS'), null, 'written neither way, one of them');
select is(import_category_id('pgtap towels'), '00000000-0000-0000-0000-00000000ca93'::uuid, 'spaces around a name don''t matter');
select is(import_category_id('pgTAP Nothing'), null, 'no such category');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
insert into import_batches (id, source, new_categories, new_attributes) values
  ('00000000-0000-0000-0000-00000000e901', 'Generic CSV',
   '[{"name": " pgTAP Hats ", "serialized": false}, {"name": "PGTAP TOWELS", "serialized": false}]',
   '[{"category": "pgtap socks", "name": "length", "value_type": "enum"}]');
insert into import_rows (batch_id, row_no, kind, data) values
  ('00000000-0000-0000-0000-00000000e901', 1, 'product', '{"category": "pgTAP Socks", "name": "pgTAP Crew", "price": "12", "cost": "4"}'),
  ('00000000-0000-0000-0000-00000000e901', 2, 'product', '{"category": "pgtap socks", "name": "pgTAP Ankle", "price": "8", "attributes": {"length": " Short "}}'),
  ('00000000-0000-0000-0000-00000000e901', 3, 'product', '{"category": "pgTAP Towels", "name": "pgTAP Towel", "price": "15"}'),
  ('00000000-0000-0000-0000-00000000e901', 4, 'product', '{"category": "pgTAP Hats", "name": "pgTAP Visor"}'),
  -- the field was added to the other category only
  ('00000000-0000-0000-0000-00000000e901', 5, 'product', '{"category": "pgTAP Socks", "name": "pgTAP Knee", "attributes": {"length": "Long"}}');
select is(preview_import('00000000-0000-0000-0000-00000000e901'), '{"new": 3, "update": 1, "skip": 0, "error": 1}'::jsonb, 'the file can be checked');
select is((select message from import_rows where batch_id = '00000000-0000-0000-0000-00000000e901' and row_no = 5),
          'pgTAP Socks has no field "length"', 'a new field goes to the category it names, not its twin');
select is(post_import('00000000-0000-0000-0000-00000000e901', true), '{"new": 3, "update": 1, "skip": 0, "error": 1}'::jsonb, 'and posted');
select is((select category_id from products where name = 'pgTAP Ankle'), '00000000-0000-0000-0000-00000000ca92'::uuid, 'each row goes in its own category');
select is((select category_id from products where name = 'pgTAP Towel'), '00000000-0000-0000-0000-00000000ca93'::uuid, 'a name with spaces is found');
select is((select count(*)::int from categories where lower(btrim(name)) = 'pgtap towels'), 1, 'not added a second time');
select is((select count(*)::int from categories where name = 'pgTAP Hats'), 1, 'a new one is added without its spaces');
select is((select enum_values from attribute_defs where category_id = '00000000-0000-0000-0000-00000000ca92' and name = 'length'),
          '["Short"]'::jsonb, 'a new dropdown choice too');

-- Price history names the import; the next change by hand is an edit again.
select results_eq($$ select field, old_value, new_value, source from product_price_changes
                      where product_id = '00000000-0000-0000-0000-00000000bb91' and source <> 'created' $$,
                  $$ values ('sell_price'::text, 10.00::numeric, 12.00::numeric, 'import'::text) $$, 'a price changed by an import says so');
update products set sell_price = 13 where id = '00000000-0000-0000-0000-00000000bb91';
select is((select source from product_price_changes where product_id = '00000000-0000-0000-0000-00000000bb91' and new_value = 13), 'edit', 'an edit afterwards is an edit');

-- A batch that can't be read.
insert into import_batches (id, source, new_categories) values
  ('00000000-0000-0000-0000-00000000e902', 'Generic CSV', '[{"name": "pgTAP Odd", "serialized": "maybe"}]');
select throws_like($$ select preview_import('00000000-0000-0000-0000-00000000e902') $$, 'The new category pgTAP Odd must say true or false%',
                   'tracking each item is true or false');

-- A short gift card code; one email row and one phone-only row for the same person.
insert into import_batches (id, source) values ('00000000-0000-0000-0000-00000000e903', 'Generic CSV');
insert into import_rows (batch_id, row_no, kind, data) values
  ('00000000-0000-0000-0000-00000000e903', 1, 'customer', '{"first_name": "Gil", "last_name": "pgTAP-M", "gift_card_code": "12", "gift_card_balance": "10"}'),
  ('00000000-0000-0000-0000-00000000e903', 2, 'customer', '{"first_name": "Hal", "last_name": "pgTAP-M", "gift_card_code": "1234", "gift_card_balance": "10"}');
select is(preview_import('00000000-0000-0000-0000-00000000e903'), '{"new": 1, "update": 0, "skip": 0, "error": 1}'::jsonb, 'customers are checked');
select is((select message from import_rows where batch_id = '00000000-0000-0000-0000-00000000e903' and row_no = 1),
          'Gift card code 12 must be 4 to 60 characters: a short code is easy to guess', 'a short gift card code is a problem');

-- Once the day is closed, balances can't be added to it: the preview says so.
select tests.clear_authentication();
update settings set time_zone = 'America/Chicago' where id;
insert into day_closes (business_day, report, closed_from, closed_to)
values ((now() at time zone 'America/Chicago')::date, '{}', now() - interval '1 hour', now() + interval '1 hour');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
insert into import_batches (id, source) values ('00000000-0000-0000-0000-00000000e904', 'Generic CSV');
insert into import_rows (batch_id, row_no, kind, data) values
  ('00000000-0000-0000-0000-00000000e904', 1, 'customer', '{"first_name": "Ida", "last_name": "pgTAP-N", "store_credit": "10"}'),
  ('00000000-0000-0000-0000-00000000e904', 2, 'customer', '{"first_name": "Jon", "last_name": "pgTAP-N"}');
select is(preview_import('00000000-0000-0000-0000-00000000e904'), '{"new": 1, "update": 0, "skip": 0, "error": 1}'::jsonb,
          'on a closed day only the rows with balances have a problem');
select matches((select message from import_rows where batch_id = '00000000-0000-0000-0000-00000000e904' and row_no = 1),
               '^That business day .* has been closed', 'and it says why');
select lives_ok($$ select post_import('00000000-0000-0000-0000-00000000e904', true) $$, 'the others can still come in');
select is((select string_agg(first_name, ',') from customers where last_name = 'pgTAP-N'), 'Jon', 'without the one with a balance');

-- Saved column choices keep who changed them last.
insert into import_mappings (id, source, headers_key, mapping) values ('00000000-0000-0000-0000-00000000e9f1', 'Generic CSV', 'pgtap|a', '{}');
select tests.clear_authentication();
select tests.create_staff('00000000-0000-0000-0000-0000000009a2', 'admin6e@test.local', 'admin');
select tests.authenticate_as('00000000-0000-0000-0000-0000000009a2');
update import_mappings set mapping = '{"a": 1}' where id = '00000000-0000-0000-0000-00000000e9f1';
select is((select updated_by from import_mappings where id = '00000000-0000-0000-0000-00000000e9f1'),
          '00000000-0000-0000-0000-0000000009a2'::uuid, 'whoever changed them last');

-- Setup steps are ticked one at a time (0150).
select is(set_setup_step('tax', true), true, 'an admin ticks a step');
select is(set_setup_step('drawers', true), true, 'and another');
select is(set_setup_step('drawers', true), true, 'twice');
select is((select setup_checked_steps from settings where id), array['tax', 'drawers'], 'both are kept, once each');
select is(set_setup_step('tax', false), true, 'one is undone');
select is((select setup_checked_steps from settings where id), array['drawers'], 'the other stays');
select throws_like($$ select set_setup_step('payroll', true) $$, '%ck_settings_setup_checked_steps%', 'only real steps');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select is(set_setup_step('tax', true), false, 'staff change nothing');

-- An account waiting for approval can't import or see the checklist.
select tests.authenticate_as('00000000-0000-0000-0000-0000000009a1');
select throws_ok($$ select preview_import('00000000-0000-0000-0000-00000000e902') $$, '42501', null, 'a pending account can''t check an import');
select throws_ok($$ select post_import('00000000-0000-0000-0000-00000000e902') $$, '42501', null, 'or post one');
select throws_like($$ select * from shop_setup_status() $$, '%Only admins%', 'or see the setup checklist');
select tests.act_as_anon();
select throws_like($$ select set_setup_step('tax', true) $$, '%permission denied%', 'signed-out visitors can''t tick steps');
select tests.clear_authentication();
select is((select setup_checked_steps from settings where id), array['drawers'], 'and nothing changed');

select * from finish();
rollback;
