-- Purchase order emails after the 4C review (0125): Send again is admin-only,
-- follows the order's status and cap, and resends the order as it is now; a
-- cancelled or closed order's queued email isn't sent; the email names the contact.
begin;
\ir helpers/setup.psql

select plan(10);

insert into vendors (id, name, email, contact_name) values
  ('00000000-0000-0000-0000-0000000007e1', 'String House', 'orders@stringhouse.test', 'Dana Rep');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
create temp table po as
select save_purchase_order(null, '00000000-0000-0000-0000-0000000007e1',
  '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":4}]', null) as id;
create temp table mail as select queue_purchase_order_email((select id from po), 'orders@stringhouse.test') as id;
select ok((select body like '%Attention: Dana Rep%' and html like '%Dana Rep%' from notifications where id = (select id from mail)),
          'the email names the vendor''s contact, like the printed order');

-- The send failed; the order was then changed.
select tests.clear_authentication();
update notifications set status = 'failed', finished_at = now(), error = 'Bounced' where id = (select id from mail);
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select save_purchase_order((select id from po), '00000000-0000-0000-0000-0000000007e1',
  '[{"product_id":"00000000-0000-0000-0000-0000000000b1","qty":9}]', null);

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a1');
select throws_ok($$ select resend_notification((select id from mail)) $$, '42501',
                 'Only an admin can create or change purchase orders', 'staff can''t send a purchase order email again');

select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select lives_ok($$ select resend_notification((select id from mail)) $$, 'an admin sends it again');
select results_eq($$ select status, body like '%9 × TestBrand Test String 16%' from notifications where id = (select id from mail) $$,
                  $$ values ('queued'::text, true) $$, 'it goes back in the queue with the order as it is now');

-- The cap counts each email and each time it was sent again (0129: from send_times).
select tests.clear_authentication();
update notifications set status = 'failed', finished_at = now(),
       send_times = array[now(), now(), now(), now(), now()] where id = (select id from mail);
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
select throws_ok($$ select resend_notification((select id from mail)) $$, '22023',
                 'PO-' || (select number from purchase_orders) || ' was already emailed 5 times in the last hour; try again later',
                 'Send again counts toward the order''s 5 an hour');

-- A cancelled order: Send again is refused, and a queued email isn't sent.
select tests.clear_authentication();
update notifications set send_times = array[now()] where id = (select id from mail);
select tests.authenticate_as('00000000-0000-0000-0000-0000000000a2');
create temp table mail2 as select queue_purchase_order_email((select id from po), 'orders@stringhouse.test') as id;
select set_purchase_order_status((select id from po), 'cancel');
select throws_ok($$ select resend_notification((select id from mail)) $$, '22023',
                 'PO-' || (select number from purchase_orders) || ' is cancelled; it can''t be emailed',
                 'a cancelled order''s email can''t be sent again');
select tests.clear_authentication();
select results_eq(
  $$ select status, error from claim_notifications(null, null, 20, (select id from mail2)) $$,
  $$ values ('skipped'::text, 'PO-' || (select number from purchase_orders) || ' was cancelled, so the email wasn''t sent') $$,
  'an email queued before the order was cancelled isn''t sent');

-- The sender's claim uses the combined check (ready notices as before: tests 54, 69).
select is((select prosrc like '%notification_stale_reason(v_row)%' from pg_proc where proname = 'claim_notifications'), true,
          'the sender''s claim uses the combined check');
select is(
  (select array_agg(p.proname::text order by p.proname) from pg_proc p
    where p.proname in ('notification_stale_reason', 'purchase_order_email_content')
      and has_function_privilege('authenticated', p.oid, 'execute')),
  null::text[], 'the helpers can''t be called by signed-in users');
select is((select prosecdef from pg_proc where proname = 'resend_notification'), true,
          'Send again still runs with the owner''s rights (and is in test 13''s list)');

select * from finish();
rollback;
