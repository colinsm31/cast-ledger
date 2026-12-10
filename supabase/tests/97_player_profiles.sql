-- Player profiles on customers (0136).
begin;
\ir helpers/setup.psql

select plan(14);

insert into products (id, category_id, brand, name, sell_price, cost, attributes, is_active)
select '00000000-0000-0000-0000-000000000971', id, 'OldBrand', 'Gone String', 15, 5, '{"color":"Black","gauge":"17"}', false
  from categories where name = 'Strings';

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');

select lives_ok($$
  update customers
     set preferred_main_product_id = '00000000-0000-0000-0000-0000000000b1', preferred_main_tension = 52,
         preferred_cross_product_id = '00000000-0000-0000-0000-0000000000b1', preferred_cross_tension = 50.5,
         play_level = ' 3.5 ', player_notes = '  Likes it tight on humid days '
   where id = '00000000-0000-0000-0000-0000000000c1' $$, 'staff save a player profile');
select results_eq(
  $$ select preferred_main_tension, preferred_cross_tension, play_level, player_notes from customers
      where id = '00000000-0000-0000-0000-0000000000c1' $$,
  $$ values (52.0::numeric(4,1), 50.5::numeric(4,1), '3.5'::text, 'Likes it tight on humid days'::text) $$,
  'with the level and notes trimmed');

select throws_like($$ update customers set preferred_main_product_id = '00000000-0000-0000-0000-0000000000b2'
                      where id = '00000000-0000-0000-0000-0000000000c1' $$,
                   'The preferred mains (TestBrand Test Racquet 100) isn''t a string', 'a preferred mains must be a string');
select throws_like($$ update customers set preferred_cross_product_id = '00000000-0000-0000-0000-0000000000b2'
                      where id = '00000000-0000-0000-0000-0000000000c1' $$,
                   'The preferred crosses (TestBrand Test Racquet 100) isn''t a string', 'so must the crosses');
select throws_like($$ update customers set preferred_main_product_id = '00000000-0000-0000-0000-000000000971'
                      where id = '00000000-0000-0000-0000-0000000000c1' $$,
                   'OldBrand Gone String is no longer active, so it can''t be a preferred string', 'an inactive string can''t be chosen');
select throws_like($$ update customers set preferred_main_tension = 95 where id = '00000000-0000-0000-0000-0000000000c1' $$,
                   '%ck_customers_player_profile%', 'a tension is 10 to 90 lbs');
select throws_like($$ update customers set preferred_cross_tension = 5 where id = '00000000-0000-0000-0000-0000000000c1' $$,
                   '%ck_customers_player_profile%', 'on both sides');
select throws_like($$ update customers set play_level = repeat('x', 41) where id = '00000000-0000-0000-0000-0000000000c1' $$,
                   '%ck_customers_player_profile%', 'a level is at most 40 characters');
select throws_like($$ update customers set player_notes = repeat('x', 501) where id = '00000000-0000-0000-0000-0000000000c1' $$,
                   '%ck_customers_player_profile%', 'notes are at most 500');

select lives_ok($$ update customers set play_level = '  ', player_notes = '' where id = '00000000-0000-0000-0000-0000000000c1' $$,
                'a blank level or notes clears them');
select is((select play_level is null and player_notes is null from customers where id = '00000000-0000-0000-0000-0000000000c1'),
          true, 'saved as empty');

-- A string made inactive after it was chosen stays on the profile.
select tests.clear_authentication();
update products set is_active = false where id = '00000000-0000-0000-0000-0000000000b1';
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select lives_ok($$ update customers set preferred_main_tension = 53 where id = '00000000-0000-0000-0000-0000000000c1' $$,
                'a profile with a string made inactive since can still be edited');

select lives_ok($$ insert into customers (first_name, last_name, preferred_main_tension) values ('New', 'Player', 48) $$,
                'a new customer can start with a tension alone');

select ok((select count(*) >= 8 from lookup_values where kind = 'play_level'), 'the level list starts with the usual ratings');

select * from finish();
rollback;
