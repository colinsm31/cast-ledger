-- Customers in an import (0144).
begin;
\ir helpers/setup.psql

select plan(22);

-- Fixture customer: Pat Tester, (225)555-0100, pat@test.local, no racquets.
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
insert into import_batches (id, source) values ('00000000-0000-0000-0000-00000000e301', 'Generic CSV');
insert into import_rows (batch_id, row_no, kind, data) values
  -- 1: new, with store credit, a gift card and a racquet
  ('00000000-0000-0000-0000-00000000e301', 1, 'customer',
   '{"first_name": "Jo", "last_name": "pgTAP", "phone": "225-555-0199", "email": "jo@pgtap.test",
     "store_credit": "$12.50", "gift_card_code": "GC-PGTAP-1", "gift_card_balance": "25",
     "racquet_brand": "Wilson", "racquet_model": "Clash 100", "racquet_grip": "4 3/8", "racquet_barcode": "R-PGTAP-1"}'),
  -- 2: Pat by phone (different format): adds a racquet; store credit not added
  ('00000000-0000-0000-0000-00000000e301', 2, 'customer',
   '{"first_name": "Patricia", "last_name": "Tester", "phone": "+1 (225) 555 0100", "store_credit": "5",
     "racquet_brand": "Head", "racquet_model": "Speed"}'),
  -- 3: same customer as row 1
  ('00000000-0000-0000-0000-00000000e301', 3, 'customer', '{"first_name": "Jo", "last_name": "pgTAP", "email": "JO@pgtap.test"}'),
  -- 4: bad email
  ('00000000-0000-0000-0000-00000000e301', 4, 'customer', '{"first_name": "Al", "last_name": "pgTAP", "email": "al at home"}'),
  -- 5: a balance with no card
  ('00000000-0000-0000-0000-00000000e301', 5, 'customer', '{"first_name": "Bo", "last_name": "pgTAP", "gift_card_balance": "10"}'),
  -- 6: a racquet tag already on a product
  ('00000000-0000-0000-0000-00000000e301', 6, 'customer',
   '{"first_name": "Cy", "last_name": "pgTAP", "racquet_model": "Frame", "racquet_barcode": "012345678905"}'),
  -- 7: no name
  ('00000000-0000-0000-0000-00000000e301', 7, 'customer', '{"email": "nobody@pgtap.test"}'),
  -- 8: a product row in the same file
  ('00000000-0000-0000-0000-00000000e301', 8, 'product', '{"category": "Strings", "name": "pgTAP Gut", "price": "40"}');

select is(preview_import('00000000-0000-0000-0000-00000000e301'),
          '{"new": 2, "update": 1, "skip": 0, "error": 5}'::jsonb, 'customer and product rows are checked together');
create temp table r as select row_no, action, message from import_rows where batch_id = '00000000-0000-0000-0000-00000000e301';
select is((select message from r where row_no = 1),
          'New customer · $12.50 store credit · gift card GC-PGTAP-1 $25.00 · racquet Wilson Clash 100',
          'a new customer with their balances and racquet');
select is((select action || ': ' || message from r where row_no = 2),
          'update: Pat Tester: adds racquet Head Speed · store credit not added: they''re already here',
          'matched by phone: adds what''s missing, never store credit again');
select is((select message from r where row_no = 3), 'Same customer as row 1', 'the same customer twice is caught (email, any case)');
select is((select message from r where row_no = 4), '"al at home" isn''t an email address', 'a bad email');
select is((select message from r where row_no = 5), 'A gift card balance needs the card''s code', 'a balance needs a card');
select is((select message from r where row_no = 6), 'Racquet tag 012345678905 is already the UPC of TestBrand Test String 16',
          'a racquet tag already in use');
select is((select message from r where row_no = 7), 'No name', 'a name is needed');
select is((select action from r where row_no = 8), 'new', 'the product row still works');

-- The same two customers, kept for a second file below (posting clears them).
insert into import_batches (id, source) values ('00000000-0000-0000-0000-00000000e302', 'Generic CSV');
insert into import_rows (batch_id, row_no, kind, data)
select '00000000-0000-0000-0000-00000000e302', row_no, kind, data
  from import_rows where batch_id = '00000000-0000-0000-0000-00000000e301' and row_no in (1, 2);

select is(post_import('00000000-0000-0000-0000-00000000e301', true),
          '{"new": 2, "update": 1, "skip": 0, "error": 5}'::jsonb, 'posted, leaving the errors out');

-- Row 1
select is((select phone_number || ' / ' || email from customers where last_name = 'pgTAP'), '225-555-0199 / jo@pgtap.test',
          'the new customer is added');
select is((select email_opt_in or sms_opt_in from customers where last_name = 'pgTAP'), false, 'opted in to nothing');
select is((select balance from customer_store_credit s join customers c on c.id = s.customer_id where c.last_name = 'pgTAP'),
          12.50, 'with their store credit');
select is((select reason from store_credit_txns t join customers c on c.id = t.customer_id where c.last_name = 'pgTAP'),
          'Import IMP-' || (select number from import_batches where id = '00000000-0000-0000-0000-00000000e301'),
          'recorded as the import');
select is((select balance from gift_card_balance where code = 'GC-PGTAP-1'), 25.00, 'their gift card and its balance');
select is((select c.last_name from gift_cards g join customers c on c.id = g.customer_id where g.code = 'GC-PGTAP-1'), 'pgTAP',
          'the card belongs to them');
select is((select brand || ' ' || model || ' ' || grip_size || ' ' || barcode from customer_rackets r
             join customers c on c.id = r.customer_id where c.last_name = 'pgTAP'),
          'Wilson Clash 100 4 3/8 R-PGTAP-1', 'and their racquet');

-- Row 2
select is((select first_name from customers where id = '00000000-0000-0000-0000-0000000000c1'), 'Pat', 'a matched customer''s name isn''t overwritten');
select is((select count(*)::int from store_credit_txns where customer_id = '00000000-0000-0000-0000-0000000000c1'), 0,
          'and no store credit is added');
select is((select model from customer_rackets where customer_id = '00000000-0000-0000-0000-0000000000c1'), 'Speed',
          'their missing racquet is added');

-- The same customers again change nothing.
select is(post_import('00000000-0000-0000-0000-00000000e302'), '{"new": 0, "update": 0, "skip": 2, "error": 0}'::jsonb,
          'the same customers again are skipped');
select is((select balance from customer_store_credit s join customers c on c.id = s.customer_id where c.last_name = 'pgTAP'),
          12.50, 'store credit isn''t doubled');

select * from finish();
rollback;
