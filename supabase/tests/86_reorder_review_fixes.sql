-- Reorder suggestions after the 4C review (0124): string used on jobs counts as
-- sold, on order is net of what's received, and the vendor's active flag.
begin;
\ir helpers/setup.psql

select plan(5);

insert into vendors (id, name) values ('00000000-0000-0000-0000-0000000007e1', 'String House');
-- The string: 10 on hand, reorder at 10, from String House.
update products set reorder_point = 10, vendor_id = '00000000-0000-0000-0000-0000000007e1'
 where id = '00000000-0000-0000-0000-0000000000b1';

-- Two string jobs completed this week used 2 sets (as advance_string_job records them).
insert into inventory_txns (txn_type, product_id, qty, note) values
  ('consume', '00000000-0000-0000-0000-0000000000b1', -1, 'String job completed'),
  ('consume', '00000000-0000-0000-0000-0000000000b1', -1, 'String job completed');
-- One more, long ago, outside the window.
insert into inventory_txns (txn_type, product_id, qty, note, created_at) values
  ('consume', '00000000-0000-0000-0000-0000000000b1', -1, 'String job completed', now() - interval '20 weeks');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select results_eq(
  $$ select on_hand, sold, suggested_qty from report_reorder_suggestions(8, 'America/Chicago')
      where product_id = '00000000-0000-0000-0000-0000000000b1' $$,
  $$ values (7::numeric, 2::numeric, 5::numeric) $$,
  'string used on jobs in the window counts as sold (and the suggestion covers it)');

-- On order is what's still open: 6 ordered, 4 received.
select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
  '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":6}]', null);
select set_purchase_order_status((select id from purchase_orders), 'send');
select receive_purchase_order((select id from purchase_orders),
  jsonb_build_array(jsonb_build_object('po_line_id', (select id from po_lines), 'qty', 4)), null);
select tests.clear_authentication();
update products set reorder_point = 20 where id = '00000000-0000-0000-0000-0000000000b1';
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select results_eq(
  $$ select on_hand, on_order from report_reorder_suggestions(8, 'America/Chicago')
      where product_id = '00000000-0000-0000-0000-0000000000b1' $$,
  $$ values (11::numeric, 2.000::numeric) $$,
  'what''s received leaves on order and goes into on hand');

-- The vendor's active flag comes back with each row.
select is((select vendor_is_active from report_reorder_suggestions(8, 'America/Chicago')
            where product_id = '00000000-0000-0000-0000-0000000000b1'), true, 'an active vendor says so');
update vendors set is_active = false where id = '00000000-0000-0000-0000-0000000007e1';
select is((select vendor_is_active from report_reorder_suggestions(8, 'America/Chicago')
            where product_id = '00000000-0000-0000-0000-0000000000b1'), false,
          'an inactive vendor says so, so the screen asks for another');
select is(
  (select prosecdef from pg_proc where proname = 'report_reorder_suggestions'), false,
  'still runs with the caller''s rights');

select * from finish();
rollback;
