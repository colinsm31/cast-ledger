-- Vendors and each product's default vendor (0119).
begin;
\ir helpers/setup.psql

select plan(13);

-- Who can add and change vendors --------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select throws_ok($$ insert into vendors (name) values ('Racquet Supply Co') $$, '42501', null,
                 'staff can''t add a vendor');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select lives_ok(
  $$ insert into vendors (id, name, contact_name, email, phone, account_number, terms)
     values ('00000000-0000-0000-0000-0000000007e1', 'Racquet Supply Co', 'Dana Rep', 'orders@racquetsupply.test',
             '(800) 555-0199', 'ACE-4471', 'Net 30') $$,
  'an admin adds a vendor with contact, account number and terms');
select throws_ok($$ insert into vendors (name) values ('  racquet SUPPLY co ') $$, '23505', null,
                 'vendor names are unique, ignoring case and spaces');
select throws_ok($$ insert into vendors (name, email) values ('String House', 'not an email') $$, '23514', null,
                 'a vendor email must look like an email');
select throws_ok($$ insert into vendors (name) values ('   ') $$, '23514', null,
                 'a vendor needs a name');
select lives_ok($$ update vendors set terms = 'Net 45', is_active = false where id = '00000000-0000-0000-0000-0000000007e1' $$,
                'an admin edits a vendor and can mark it inactive');
select throws_ok($$ delete from vendors where id = '00000000-0000-0000-0000-0000000007e1' $$, '42501', null,
                 'vendors aren''t deleted');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select results_eq($$ select name, terms, is_active, created_by from vendors $$,
                  $$ values ('Racquet Supply Co'::text, 'Net 45'::text, false, '00000000-0000-0000-0000-0000000000a2'::uuid) $$,
                  'staff read vendors, with who added them');
update vendors set terms = 'Net 10' where id = '00000000-0000-0000-0000-0000000007e1';
select is((select terms from vendors where id = '00000000-0000-0000-0000-0000000007e1'), 'Net 45',
          'a staff update changes nothing');

-- Each product's default vendor ---------------------------------------------
select lives_ok(
  $$ update products set vendor_id = '00000000-0000-0000-0000-0000000007e1', vendor_sku = 'RS-STR-16'
      where id = '00000000-0000-0000-0000-0000000000b1' $$,
  'staff set a product''s default vendor and vendor SKU');
select throws_ok(
  $$ update products set vendor_sku = '  ' where id = '00000000-0000-0000-0000-0000000000b1' $$, '23514', null,
  'a blank vendor SKU is refused (leave it empty instead)');
select throws_ok(
  $$ update products set vendor_id = '00000000-0000-0000-0000-00000000dead' where id = '00000000-0000-0000-0000-0000000000b1' $$,
  '23503', null, 'the default vendor must be a real vendor');

-- An account waiting for approval sees no vendors.
select tests.clear_authentication();
select tests.create_staff('00000000-0000-0000-0000-0000000000a3', 'pending@test.local', 'pending');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a3');
select is((select count(*)::int from vendors), 0, 'a pending account can''t read vendors');

select * from finish();
rollback;
