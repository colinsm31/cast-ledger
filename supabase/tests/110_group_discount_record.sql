-- Group discounts on a changed price (0151).
begin;
\ir helpers/setup.psql

select plan(7);

update settings set staff_discount_cap = 0, stringing_labor = 20 where id;
insert into customers (id, first_name, last_name) values ('00000000-0000-0000-0000-000000001c01', 'Team', 'Player');
insert into customer_groups (id, name, kind, product_discount_percent) values
  ('00000000-0000-0000-0000-000000001901', 'Lions', 'team', 10);
insert into customer_group_members (group_id, customer_id) values
  ('00000000-0000-0000-0000-000000001901', '00000000-0000-0000-0000-000000001c01');
-- The fixture string sells at $20; 10% of it is $2.
create function pg_temp.line_at(p_price numeric) returns jsonb language sql as $$
  select quote_sale(jsonb_build_array(jsonb_build_object('product_id', '00000000-0000-0000-0000-0000000000b1', 'qty', 1,
                      'unit_price', p_price, 'group_id', '00000000-0000-0000-0000-000000001901')),
                    '00000000-0000-0000-0000-000000001c01');
$$;
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');

select is((pg_temp.line_at(20)->'lines'->0->>'line_discount')::numeric, 0.10, 'at the catalog price it''s the group''s 10%');
select results_eq($$ select (q->>'line_discount_each')::numeric, (q->>'line_discount')::numeric, (q->>'unit_price')::numeric
                       from (select pg_temp.line_at(18)->'lines'->0 as q) x $$,
                  $$ values (2.00::numeric, 2.00::numeric, 16.00::numeric) $$, 'at a typed $18 it''s $2 off, not 10%');
select is((pg_temp.line_at(25)->'lines'->0->>'line_discount')::numeric, 2.00, 'at a higher typed price too');
select is((pg_temp.line_at(1.5)->'lines'->0->>'unit_price')::numeric, 0::numeric, 'a price below the group''s $2 comes to $0');
select is((pg_temp.line_at(1.5)->>'max_discount_percent')::numeric, 90.00, 'and 90% of it is staff''s: the group''s whole $2 isn''t counted');
select is((pg_temp.line_at(18)->>'max_discount_percent')::numeric, 10.00, 'a $2 price change still counts as 10%');
select is((pg_temp.line_at(20)->>'max_discount_percent')::numeric, 0::numeric, 'and the group price alone as nothing');

select * from finish();
rollback;
