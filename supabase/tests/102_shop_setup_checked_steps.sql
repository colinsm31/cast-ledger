-- Setup steps ticked off by hand (0141).
begin;
\ir helpers/setup.psql

select plan(5);

select hasnt_column('settings', 'setup_skipped_steps', 'the old column name is gone');
select col_default_is('settings', 'setup_checked_steps', '{}'::text, 'nothing is ticked off to start');

-- Every shop has the starter categories, so that step waits for a person.
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select is((select done or checked from shop_setup_status() where step = 'categories'), false,
          'categories aren''t done just because some exist');
select lives_ok($$ update settings set setup_checked_steps = array['categories'] where id $$,
                'an admin says the categories are right');
select is((select checked from shop_setup_status() where step = 'categories'), true,
          'and the step shows as ticked off');

select * from finish();
rollback;
