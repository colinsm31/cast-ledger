-- Emailing a purchase order to its vendor (0123).
begin;
\ir helpers/setup.psql

select plan(15);

update settings set shop_name = 'Ace <Racquets>', shop_address = E'1 Court St\nBaton Rouge, LA', time_zone = 'America/Chicago' where id;
insert into vendors (id, name, email, account_number, terms) values
  ('00000000-0000-0000-0000-0000000007e1', 'Racquet & Supply Co', 'orders@racquetsupply.test', 'ACE-4471', 'Net 30');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
create temp table po as
select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
  '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":12,"unit_cost":7.50,"vendor_sku":"RS-16"},
    {"product_id":"00000000-0000-0000-0000-0000000000b2","qty":2}]', 'Ship by <Friday>') as id;

-- Only admins -----------------------------------------------------------------------
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select throws_ok($$ select queue_purchase_order_email((select id from po), 'orders@racquetsupply.test') $$, '42501',
                 'Only an admin can create or change purchase orders', 'staff can''t email a purchase order');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select throws_ok($$ select queue_purchase_order_email((select id from po), 'not an email') $$, '22023',
                 'Enter a valid email address for the vendor', 'the address must be an email');

-- Emailing a draft queues it and sends the order ------------------------------------
create temp table sent as select queue_purchase_order_email((select id from po), ' orders@racquetsupply.test ') as id;
select results_eq(
  $$ select kind, channel, to_address, status, customer_id, created_by from notifications where id = (select id from sent) $$,
  $$ values ('purchase_order'::text, 'email'::text, 'orders@racquetsupply.test'::text, 'queued'::text, null::uuid,
             '00000000-0000-0000-0000-0000000000a2'::uuid) $$,
  'the email joins the message queue, addressed to the vendor');
select is((select subject from notifications where id = (select id from sent)),
          'Purchase order PO-' || (select number from purchase_orders) || ' from Ace <Racquets>', 'the subject names the order and shop');
select results_eq($$ select status, sent_by from purchase_orders where id = (select id from po) $$,
                  $$ values ('sent'::text, '00000000-0000-0000-0000-0000000000a2'::uuid) $$,
                  'emailing a draft marks it sent');

-- What the email says -----------------------------------------------------------------
create temp table body as select body, html from notifications where id = (select id from sent);
select ok((select body like '%12 × TestBrand Test String 16 (RS-16) @ $7.50%' from body), 'each line: qty, product, vendor SKU, cost');
select ok((select body like '%2 × TestBrand Test Racquet 100%' and body not like '%Racquet 100 (%' from body),
          'a line with no SKU or cost leaves them out');
select ok((select body like '%Total: $90.00%' from body), 'the total counts the costed lines');
select ok((select body like '%Our account: ACE-4471%' and body like '%Terms: Net 30%' from body),
          'the shop''s account number and terms are on it');
select ok((select html like '%Ace &lt;Racquets&gt;%' and html like '%Racquet &amp; Supply Co%' and html like '%Ship by &lt;Friday&gt;%' from body),
          'names and notes are escaped in the HTML');
select ok((select html like '%Baton Rouge, LA%' and html like '%RS-16%' from body), 'the shop''s address and the SKU are in the HTML');

-- Again, then the limits ----------------------------------------------------------------
select lives_ok($$ select queue_purchase_order_email((select id from po), 'rep@racquetsupply.test') $$,
                'a sent order can be emailed again, to another address');
select tests.clear_authentication();
insert into notifications (kind, channel, purchase_order_id, to_address, subject, body, html)
select 'purchase_order', 'email', (select id from po), 'x@y.test', 's', 'b', 'h' from generate_series(1, 3);
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select throws_ok($$ select queue_purchase_order_email((select id from po), 'orders@racquetsupply.test') $$, '22023',
                 'PO-' || (select number from purchase_orders) || ' was already emailed 5 times in the last hour; try again later',
                 'an order is emailed at most 5 times an hour');
select set_purchase_order_status((select id from po), 'cancel');
select throws_ok($$ select queue_purchase_order_email((select id from po), 'orders@racquetsupply.test') $$, '22023',
                 'PO-' || (select number from purchase_orders) || ' is cancelled; it can''t be emailed',
                 'a cancelled order isn''t emailed');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select is((select count(*)::int from notifications where purchase_order_id = (select id from po)), 5,
          'staff see the emails in the message log');

select * from finish();
rollback;
