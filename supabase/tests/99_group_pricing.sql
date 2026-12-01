-- Coach, team and club prices at the register (0138).
begin;
\ir helpers/setup.psql

select plan(22);

-- Staff may give no discount at all on their own: the group price must still go through.
update settings set staff_discount_cap = 0, stringing_labor = 25 where id;

insert into customers (id, first_name, last_name) values
  ('00000000-0000-0000-0000-000000000c91', 'Team', 'Player'),
  ('00000000-0000-0000-0000-000000000c92', 'Not', 'Member');
insert into customer_groups (id, name, kind, product_discount_percent, stringing_labor_price) values
  ('00000000-0000-0000-0000-000000000991', 'Kim Academy', 'coach', 10, 15),
  ('00000000-0000-0000-0000-000000000992', 'Old Club', 'club', 50, null),
  ('00000000-0000-0000-0000-000000000993', 'Cheap Labour', 'team', 0, 30);
insert into customer_group_members (group_id, customer_id) values
  ('00000000-0000-0000-0000-000000000991', '00000000-0000-0000-0000-000000000c91'),
  ('00000000-0000-0000-0000-000000000992', '00000000-0000-0000-0000-000000000c91'),
  ('00000000-0000-0000-0000-000000000993', '00000000-0000-0000-0000-000000000c91');
update customer_groups set is_active = false where id = '00000000-0000-0000-0000-000000000992';

insert into customer_rackets (id, customer_id, brand, model) values
  ('00000000-0000-0000-0000-000000000f91', '00000000-0000-0000-0000-000000000c91', 'Head', 'Speed');
insert into string_jobs (id, customer_racket_id, main_product_id, cross_product_id, main_tension, cross_tension,
                         price, strings_price, strung_by) values
  ('00000000-0000-0000-0000-000000000a91', '00000000-0000-0000-0000-000000000f91',
   '00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000b1', 52, 52, 45, 45, 'Pat');
select is((select labor_price from string_jobs where id = '00000000-0000-0000-0000-000000000a91'), 25::numeric,
          'the job''s labour is the shop''s $25');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');

-- ---------------------------------------------------------------------------
-- Products: the group's percent off, outside the staff limit
-- ---------------------------------------------------------------------------
create temp table q1 as
select quote_sale('[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":2,"unit_price":20,
                     "group_id":"00000000-0000-0000-0000-000000000991"}]'::jsonb,
                  '00000000-0000-0000-0000-000000000c91') as q;
select is((select q->'problems' from q1), '[]'::jsonb, 'a group price needs no admin, even with a 0% staff limit');
select is((select (q->'lines'->0) - 'taxable' - 'list_price' - 'price_changed' - 'price_reason' - 'price_before_discount' - 'ticket_discount_each' from q1),
          jsonb_build_object('line_total', 36.00, 'unit_price', 18.00, 'line_discount_each', 2.00, 'line_discount', 0.1,
                             'discount_reason', 'Group: Kim Academy', 'discount_percent', 0,
                             'customer_group_id', '00000000-0000-0000-0000-000000000991', 'group_discount_each', 2.00),
          '10% off each item, named after the group');

create temp table q2 as
select quote_sale('[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1,"unit_price":20,
                     "group_id":"00000000-0000-0000-0000-000000000991"}]'::jsonb,
                  '00000000-0000-0000-0000-000000000c91', '{"discount":0.05}'::jsonb) as q;
select is((select (q->>'max_discount_percent')::numeric from q2), 4.50, 'a ticket discount on top counts only what staff took off the catalog price ($0.90 of $20, 0139)');
select ok((select q->'problems'->0->>'message' from q2) like '4.5% off is over the staff limit of 0%%', 'and needs an admin');

-- ---------------------------------------------------------------------------
-- String jobs: labour down to the group's price
-- ---------------------------------------------------------------------------
create temp table q3 as
select quote_sale('[{"string_job_id":"00000000-0000-0000-0000-000000000a91","qty":1,"unit_price":45,
                     "group_id":"00000000-0000-0000-0000-000000000991"}]'::jsonb,
                  '00000000-0000-0000-0000-000000000c91') as q;
select results_eq(
  $$ select (q->'lines'->0->>'unit_price')::numeric, (q->'lines'->0->>'line_discount')::numeric, q->'lines'->0->>'discount_reason' from q3 $$,
  $$ values (35::numeric, 10::numeric, 'Group: Kim Academy'::text) $$,
  'a $25 labour charge comes down to the group''s $15');
create temp table q4 as
select quote_sale('[{"string_job_id":"00000000-0000-0000-0000-000000000a91","qty":1,"unit_price":45,
                     "group_id":"00000000-0000-0000-0000-000000000993"}]'::jsonb,
                  '00000000-0000-0000-0000-000000000c91') as q;
select results_eq(
  $$ select (q->'lines'->0->>'unit_price')::numeric, q->'lines'->0->>'customer_group_id' from q4 $$,
  $$ values (45::numeric, null::text) $$,
  'a group labour price above the shop''s takes nothing off');
create temp table q5 as
select quote_sale('[{"string_job_id":"00000000-0000-0000-0000-000000000a91","qty":1,"unit_price":0.5,
                     "group_id":"00000000-0000-0000-0000-000000000991"}]'::jsonb,
                  '00000000-0000-0000-0000-000000000c91') as q;
select results_eq(
  $$ select (q->'lines'->0->>'unit_price')::numeric, (q->'lines'->0->>'line_discount')::numeric from q5 $$,
  $$ values (0::numeric, 1::numeric) $$,
  'the labour cut never goes below a price already lowered (kept as 100% off)');

-- ---------------------------------------------------------------------------
-- What's refused
-- ---------------------------------------------------------------------------
select throws_like($$ select quote_sale('[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1,"unit_price":20,
                                          "group_id":"00000000-0000-0000-0000-000000000991"}]'::jsonb,
                                       '00000000-0000-0000-0000-000000000c92') $$,
                   'The customer on this ticket isn''t in Kim Academy%', 'a customer outside the group');
select throws_like($$ select quote_sale('[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1,"unit_price":20,
                                          "group_id":"00000000-0000-0000-0000-000000000991"}]'::jsonb, null) $$,
                   'The customer on this ticket isn''t in Kim Academy%', 'a ticket with no customer');
select throws_like($$ select quote_sale('[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1,"unit_price":20,
                                          "group_id":"00000000-0000-0000-0000-000000000991"}]'::jsonb, null,
                                       '{"customer_id":"00000000-0000-0000-0000-000000000c91"}'::jsonb) $$,
                   'The customer on this ticket isn''t in Kim Academy%', 'a customer slipped into the ticket box doesn''t count');
select throws_like($$ select quote_sale('[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1,"unit_price":20,
                                          "group_id":"00000000-0000-0000-0000-000000000992"}]'::jsonb,
                                       '00000000-0000-0000-0000-000000000c91') $$,
                   'Old Club is no longer active%', 'an inactive group');
select throws_like($$ select quote_sale('[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1,"unit_price":20,
                                          "group_id":"00000000-0000-0000-0000-000000000999"}]'::jsonb,
                                       '00000000-0000-0000-0000-000000000c91') $$,
                   'That group is no longer on file%', 'an unknown group');
select throws_like($$ select quote_sale('[{"gift_card_id":"00000000-0000-0000-0000-000000000999","qty":1,"unit_price":20,
                                          "group_id":"00000000-0000-0000-0000-000000000991"}]'::jsonb,
                                       '00000000-0000-0000-0000-000000000c91') $$,
                   'A gift card sale can''t have a group price', 'a gift card');
select throws_like($$ select quote_sale('[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1,"unit_price":20,"discount":0.05,
                                          "group_id":"00000000-0000-0000-0000-000000000991"}]'::jsonb,
                                       '00000000-0000-0000-0000-000000000c91') $$,
                   'A line with a group price can''t take another line discount%', 'a second line discount');

-- ---------------------------------------------------------------------------
-- The sale keeps the group
-- ---------------------------------------------------------------------------
create temp table s1 as
select record_sale('[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1,"unit_price":20,
                      "group_id":"00000000-0000-0000-0000-000000000991"},
                     {"string_job_id":"00000000-0000-0000-0000-000000000a91","qty":1,"unit_price":45,
                      "group_id":"00000000-0000-0000-0000-000000000991"}]'::jsonb,
                   '00000000-0000-0000-0000-000000000c91', '[{"method":"cash","amount":54.49}]'::jsonb, null) as id;
select results_eq(
  $$ select unit_price, line_discount, line_discount_each, discount_reason, customer_group_id from sale_lines
      where sale_id = (select id from s1) order by string_job_id nulls first $$,
  $$ values (18.00::numeric, 0.1::numeric, 2.00::numeric, 'Group: Kim Academy'::text, '00000000-0000-0000-0000-000000000991'::uuid),
            (35.00, 10, 10.00, 'Group: Kim Academy', '00000000-0000-0000-0000-000000000991') $$,
  'each line keeps its group, discount and reason');
select is((select subtotal from sales where id = (select id from s1)), 53.00::numeric, 'the sale is rung at the group prices');
select is((select price from string_jobs where id = '00000000-0000-0000-0000-000000000a91'), 35.00::numeric,
          'the job''s price becomes what was charged');

create temp table s2 as
select record_sale('[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":1,"unit_price":20}]'::jsonb,
                   '00000000-0000-0000-0000-000000000c91', '[{"method":"cash","amount":21.65}]'::jsonb, null) as id;
select is((select customer_group_id from sale_lines where sale_id = (select id from s2)), null,
          'a line without a group price keeps no group, even for a member');

select tests.clear_authentication();
select throws_like($$ delete from customer_groups where id = '00000000-0000-0000-0000-000000000991' $$,
                   '%sale_lines_customer_group_id_fkey%', 'a group used by a sale can''t be deleted');

select is(sale_ticket_with_customer('{"discount":0.1,"customer_id":"x"}'::jsonb, null), '{"discount":0.1}'::jsonb,
          'the ticket''s own customer_id is dropped');
select is(sale_ticket_with_customer(null, '00000000-0000-0000-0000-000000000c91'),
          '{"customer_id":"00000000-0000-0000-0000-000000000c91"}'::jsonb, 'and the caller''s customer put in');

select * from finish();
rollback;
