-- The guided setup checklist (0140; steps ticked by hand since 0141).
begin;
\ir helpers/setup.psql

select plan(17);

-- A brand-new shop: no name, time zone, tax, labour, categories, drawers,
-- products or other staff. (The fixtures add some; clear them first.)
delete from inventory_txns;
delete from products;
delete from attribute_defs;
alter table categories disable trigger trg_guard_strings_category;  -- Strings stays in a real shop (0148)
delete from categories;
alter table categories enable trigger trg_guard_strings_category;
delete from drawers;
update profiles set role = 'pending' where id = '00000000-0000-0000-0000-0000000000a1';
update settings set shop_name = null, time_zone = null, tax_rate = 0, stringing_labor = 0 where id;

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select is((select array_agg(step) from shop_setup_status()),
          array['shop', 'tax', 'stringing', 'categories', 'staff', 'drawers', 'products'],
          'the steps come in order');
select is((select count(*)::int from shop_setup_status() where done), 0, 'nothing is done in a new shop');
select is((select count(*)::int from shop_setup_status() where checked), 0, 'and nothing is ticked off');

-- Each step turns done from the shop's own data.
select tests.clear_authentication();
update settings set shop_name = 'Ace Racquets' where id;
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select is((select done from shop_setup_status() where step = 'shop'), false, 'a name alone isn''t enough: the time zone is needed too');

select tests.clear_authentication();
update settings set time_zone = 'America/Chicago', tax_rate = 8.25, stringing_labor = 20 where id;
insert into categories (name) values ('Strings');
select tests.create_staff('00000000-0000-0000-0000-0000000001a1', 'helper@test.local', 'staff');
insert into drawers (name, is_active) values ('Front', false);
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select is((select done from shop_setup_status() where step = 'shop'), true, 'name and time zone: shop details done');
select is((select done from shop_setup_status() where step = 'tax'), true, 'a tax rate: tax done');
select is((select done from shop_setup_status() where step = 'stringing'), true, 'a labour price: stringing done');
select is((select done from shop_setup_status() where step = 'categories'), false, 'a category alone doesn''t finish the review (0141)');
select is((select done from shop_setup_status() where step = 'staff'), true, 'a second account: staff done');
select is((select done from shop_setup_status() where step = 'drawers'), false, 'a drawer out of use doesn''t count');
select is((select done from shop_setup_status() where step = 'products'), false, 'no products yet');

-- Ticking a step off and finishing are plain admin settings.
select lives_ok($$ update settings set setup_checked_steps = array['drawers'], setup_finished_at = now() where id $$,
                'an admin ticks a step off and finishes setup');
select is((select checked from shop_setup_status() where step = 'drawers'), true, 'the step shows as ticked off');
select throws_like($$ update settings set setup_checked_steps = array['payroll'] where id $$,
                   '%ck_settings_setup_checked_steps%', 'only real steps can be ticked off');

-- Staff don't see the checklist, and can't finish it.
select tests.authenticate_as('00000000-0000-0000-0000-0000000001a1');
select throws_like($$ select * from shop_setup_status() $$, '%Only admins%', 'staff can''t see the checklist');
select lives_ok($$ update settings set setup_finished_at = null where id $$, 'a staff update runs');
select is((select setup_finished_at is not null from settings where id), true, 'but changes nothing: staff can''t reopen it');

select * from finish();
rollback;
