-- Coach, team and club groups (0137).
begin;
\ir helpers/setup.psql

select plan(20);

insert into customers (id, first_name, last_name) values
  ('00000000-0000-0000-0000-000000000c81', 'Coach', 'Kim'),
  ('00000000-0000-0000-0000-000000000c82', 'Junior', 'Player');

-- ---------------------------------------------------------------------------
-- Admins make groups; staff can't
-- ---------------------------------------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select throws_like($$ insert into customer_groups (name, kind) values ('Staff Team', 'team') $$,
                   '%row-level security%', 'staff can''t make a group');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select lives_ok($$
  insert into customer_groups (id, name, kind, contact_customer_id, product_discount_percent, stringing_labor_price)
  values ('00000000-0000-0000-0000-000000000981', 'Kim Academy', 'coach', '00000000-0000-0000-0000-000000000c81', 10, 15) $$,
  'an admin makes a coach group with pricing');
select is((select created_by from customer_groups where id = '00000000-0000-0000-0000-000000000981'),
          '00000000-0000-0000-0000-0000000000a2'::uuid, 'who made it is kept');
select throws_like($$ insert into customer_groups (name, kind) values ('kim academy', 'team') $$,
                   '%customer_groups_name_key%', 'names are unique, ignoring case');
select throws_like($$ insert into customer_groups (name, kind) values ('Lions', 'league') $$,
                   '%customer_groups_kind_check%', 'a group is a coach, team or club');
select throws_like($$ insert into customer_groups (name, kind) values (' Lions', 'team') $$,
                   '%ck_customer_groups_name%', 'a name has no stray spaces');
select throws_like($$ insert into customer_groups (name, kind, product_discount_percent) values ('Lions', 'team', 101) $$,
                   '%ck_customer_groups_discount%', 'at most 100% off');
select throws_like($$ insert into customer_groups (name, kind, product_discount_percent, stringing_labor_price) values ('Lions', 'team', 10.005, 12) $$,
                   '%ck_customer_groups_discount%', 'a percent to the hundredth');
select throws_like($$ insert into customer_groups (name, kind, stringing_labor_price) values ('Lions', 'team', 12.345) $$,
                   '%ck_customer_groups_labor%', 'a labour price in whole cents');
select throws_like($$ insert into customer_groups (name, kind, stringing_labor_price) values ('Lions', 'team', -1) $$,
                   '%ck_customer_groups_labor%', 'and not below zero');
select throws_like($$ insert into customer_groups (id, name, kind, created_by) values (gen_random_uuid(), 'Lions', 'team', '00000000-0000-0000-0000-0000000000a1') $$,
                   '%permission denied%', 'who made it can''t be typed');

-- ---------------------------------------------------------------------------
-- Members
-- ---------------------------------------------------------------------------
select lives_ok($$ insert into customer_group_members (group_id, customer_id)
                   values ('00000000-0000-0000-0000-000000000981', '00000000-0000-0000-0000-000000000c82') $$,
                'an admin adds a member');
select throws_like($$ insert into customer_group_members (group_id, customer_id)
                      values ('00000000-0000-0000-0000-000000000981', '00000000-0000-0000-0000-000000000c82') $$,
                   '%customer_group_members_pkey%', 'once');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select is((select count(*)::int from customer_group_members where customer_id = '00000000-0000-0000-0000-000000000c82'),
          1, 'staff see memberships');
select throws_like($$ insert into customer_group_members (group_id, customer_id)
                      values ('00000000-0000-0000-0000-000000000981', '00000000-0000-0000-0000-000000000c81') $$,
                   '%row-level security%', 'staff can''t add a member');
delete from customer_group_members where customer_id = '00000000-0000-0000-0000-000000000c82';
update customer_groups set product_discount_percent = 50 where id = '00000000-0000-0000-0000-000000000981';
select tests.clear_authentication();
select results_eq(
  $$ select (select count(*)::int from customer_group_members), (select product_discount_percent from customer_groups) $$,
  $$ values (1, 10::numeric) $$, 'nor remove one or change the pricing');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select lives_ok($$ update customer_groups set is_active = false, notes = 'Season over' where id = '00000000-0000-0000-0000-000000000981' $$,
                'an admin makes a group inactive');
select lives_ok($$ delete from customer_group_members where customer_id = '00000000-0000-0000-0000-000000000c82' $$,
                'and removes a member');

select tests.act_as_anon();
select throws_like($$ select count(*) from customer_groups $$, '%permission denied%', 'signed-out visitors see nothing');
select tests.clear_authentication();

delete from customer_groups where id = '00000000-0000-0000-0000-000000000981';
select is((select count(*)::int from customer_groups), 0, 'an unused group can be deleted');

select * from finish();
rollback;
