-- Registers sell from their own store's stock (0154).
begin;
\ir helpers/setup.psql

select plan(29);

select tests.add_eastside();
update locations set tax_rate = 10 where name = 'Eastside';
update settings set block_oversell = true, tax_stringing = true where id;
create function tests.string_lines(p_qty integer) returns jsonb language sql as $$
  select jsonb_build_array(jsonb_build_object('product_id', '00000000-0000-0000-0000-0000000000b1', 'qty', p_qty, 'unit_price', 20));
$$;
create function tests.frame_lines(p_barcode text) returns jsonb language sql as $$
  select jsonb_build_array(jsonb_build_object('product_id', product_id, 'product_unit_id', id, 'qty', 1, 'unit_price', 250))
    from product_units where barcode = p_barcode;
$$;
create function tests.on_hand(p_store text) returns numeric language sql as $$
  select s.on_hand from location_stock s join locations l on l.id = s.location_id
   where l.name = p_store and s.product_id = '00000000-0000-0000-0000-0000000000b1';
$$;
grant execute on all functions in schema tests to authenticated;

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select tests.at_store('00000000-0000-0000-0000-0000000000f2');
select receive_stock('00000000-0000-0000-0000-0000000000b1', 2, null, null, null);
select receive_units('00000000-0000-0000-0000-0000000000b2', '["EAST1"]');
select tests.at_store(tests.main_store());
select receive_units('00000000-0000-0000-0000-0000000000b2', '["MAIN1"]');

-- No store, no sale ---------------------------------------------------------------------------
select tests.at_store(null);
select throws_ok($$ select quote_sale(tests.string_lines(1), null) $$, '22023',
                 'Choose which store this register is in first', 'a register with no store can''t quote');
select throws_ok($$ select record_sale(tests.string_lines(1), null, '[{"method":"credit","amount":21.65}]', null) $$, '22023',
                 'Choose which store this register is in first', 'or sell');

-- Stock and tax are the store's own ------------------------------------------------------------
select tests.at_store('00000000-0000-0000-0000-0000000000f2');
select is(quote_sale(tests.string_lines(3), null) -> 'problems' -> 0 ->> 'message',
          'Not enough stock: 2 on hand, 3 on this ticket', 'Main''s 10 don''t count at Eastside');
select throws_like($$ select record_sale(tests.string_lines(3), null, '[{"method":"credit","amount":66}]', null) $$,
                   'Not enough stock%', 'nor when the sale is rung');
select is((quote_sale(tests.string_lines(2), null) ->> 'tax_rate')::numeric, 10::numeric, 'Eastside''s tax rate');
select is(quote_sale(tests.string_lines(2), null) -> 'problems', '[]'::jsonb, 'its own 2 can be sold');
select lives_ok($$ select record_sale(tests.string_lines(2), '00000000-0000-0000-0000-0000000000c1',
                                      '[{"method":"credit","amount":44}]', 'east') $$, 'and are, at 10% tax');
select is(tests.on_hand('Eastside'), 0::numeric, 'Eastside has none left');
select is(tests.on_hand('Main store'), 10::numeric, 'Main''s stock hasn''t moved');
select is((select location_id from sales where note = 'east'), '00000000-0000-0000-0000-0000000000f2'::uuid,
          'the sale is Eastside''s');
select throws_like($$ select adjust_stock('00000000-0000-0000-0000-0000000000b1', -1, null) $$, 'Only 0 of %',
                   'an adjustment can''t take Eastside below zero either');

-- A frame sells only where it is -----------------------------------------------------------------
select is(quote_sale(tests.frame_lines('MAIN1'), null) -> 'problems' -> 0 ->> 'message',
          'This frame is recorded at Main store: transfer it here first', 'a frame at the other store is a problem');
select throws_ok($$ select record_sale(tests.frame_lines('MAIN1'), null, '[{"method":"credit","amount":275}]', null) $$,
                 'P0001', 'This frame is recorded at Main store: transfer it here before selling it', 'and can''t be sold');
select lives_ok($$ select record_sale(tests.frame_lines('EAST1'), null, '[{"method":"credit","amount":275}]', 'frame') $$,
                'a frame that''s here sells');

-- A return goes into the store taking it, at the sale's own tax ----------------------------------------
select tests.at_store(tests.main_store());
select lives_ok(
  $$ select record_refund((select id from sales where note = 'east'),
       (select jsonb_build_array(jsonb_build_object('sale_line_id', l.id, 'qty', 1))
          from sale_lines l join sales s on s.id = l.sale_id where s.note = 'east'),
       '[{"method":"store_credit","amount":22}]', null, null) $$,
  'Main takes back something sold at Eastside, at Eastside''s tax');
select is(tests.on_hand('Main store'), 11::numeric, 'it''s in Main''s stock');
select is(tests.on_hand('Eastside'), 0::numeric, '…not Eastside''s');
select is((select location_id from refunds), tests.main_store(), 'the refund is Main''s');
select is((select location_id from store_credit_txns), tests.main_store(), 'and so is the store credit');
select record_refund((select id from sales where note = 'frame'),
       (select jsonb_build_array(jsonb_build_object('sale_line_id', l.id, 'qty', 1))
          from sale_lines l join sales s on s.id = l.sale_id where s.note = 'frame'),
       '[{"method":"credit","amount":275}]', null, null);
select results_eq($$ select status, location_id from product_units where barcode = 'EAST1' $$,
                  $$ values ('in_stock', tests.main_store()) $$, 'a returned frame is now at Main');
select is((quote_sale(tests.string_lines(1), null) ->> 'tax_rate')::numeric, 8.25, 'a store with no rate uses the shop''s');

-- Held tickets stay at their store ------------------------------------------------------------------------
select hold_ticket('Pat', null, '{"lines":[{"label":"x"}]}');
select tests.at_store('00000000-0000-0000-0000-0000000000f2');
select throws_ok($$ select recall_held_ticket((select id from held_tickets)) $$, 'P0001',
                 'That ticket was held at Main store: recall it there', 'another store can''t recall it');
select is((select count(*)::int from held_tickets), 1, 'and it''s still held');
select tests.at_store(tests.main_store());
select is(recall_held_ticket((select id from held_tickets)) ->> 'name', 'Pat', 'its own store can');
select throws_like($$ select recall_held_ticket(gen_random_uuid()) $$, '%recalled at another register or has expired',
                   'one that''s gone says so');

-- A string change is taxed at the register's store ----------------------------------------------------------
select tests.clear_authentication();
insert into products (id, category_id, brand, name, sell_price, attributes)
select '00000000-0000-0000-0000-0000000000b5', id, 'TestBrand', 'Dear String', 30, '{"color":"Natural","gauge":"16"}'
  from categories where name = 'Strings';
insert into inventory_txns (txn_type, product_id, qty, location_id)
values ('receive', '00000000-0000-0000-0000-0000000000b5', 5, tests.main_store());
insert into customer_rackets (id, customer_id, model)
values ('00000000-0000-0000-0000-0000000000e1', '00000000-0000-0000-0000-0000000000c1', 'Racquet');
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
insert into string_jobs (id, customer_racket_id, main_product_id, cross_product_id, main_tension, cross_tension, price)
values ('00000000-0000-0000-0000-000000000011', '00000000-0000-0000-0000-0000000000e1',
        '00000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000b1', 50, 50, 20);
select record_sale('[{"string_job_id":"00000000-0000-0000-0000-000000000011","qty":1,"unit_price":20}]',
                   '00000000-0000-0000-0000-0000000000c1', '[{"method":"credit","amount":21.65}]', null);
select tests.at_store('00000000-0000-0000-0000-0000000000f2');
select is((string_change_quote('00000000-0000-0000-0000-000000000011', '00000000-0000-0000-0000-0000000000b5',
                               '00000000-0000-0000-0000-0000000000b5') ->> 'tax')::numeric,
          (select round((string_change_quote('00000000-0000-0000-0000-000000000011', '00000000-0000-0000-0000-0000000000b5',
                               '00000000-0000-0000-0000-0000000000b5') ->> 'amount')::numeric * 0.10, 2)),
          'a dearer string is taxed at 10% at Eastside');

-- Nothing adds up stock without saying which store, except on purpose ---------------------------
-- Any alias or spacing counts (0165): sum(qty), sum( x.qty ), SUM(inventory_txns.qty).
select tests.clear_authentication();
select is(
  (select array_agg(proname::text order by proname) from pg_proc
    where pronamespace = 'public'::regnamespace and prosrc ~* 'sum\s*\(\s*(\w+\.)?qty\s*\)' and prosrc ~ 'inventory_txns'
      and prosrc !~ 'location_id'),
  null::text[],
  'functions still adding up the whole shop''s stock');
select is(
  (select array_agg(viewname::text order by viewname) from pg_views
    where schemaname = 'public' and definition ~* 'sum\s*\(\s*(\w+\.)?qty\s*\)' and definition ~ 'inventory_txns'
      and definition !~ 'location_id'),
  array['product_stock'],
  'only product_stock adds up every store, on purpose');
select is(
  (select array_agg(proname::text order by proname) from pg_proc
    where pronamespace = 'public'::regnamespace and prosrc ~ '\mproduct_stock\M'),
  array['report_inventory_value'],
  'and only the all-stores inventory report reads it');

select * from finish();
rollback;
