#!/usr/bin/env bash
# Concurrency checks for the money paths (Phase 1B).
#
# pgTAP runs on a single connection, so it can't show what happens when two
# registers hit the same balance at the same moment. This script does: for each
# scenario, session A runs the operation and holds its transaction open for a
# moment, while session B tries the same thing. With row locks in place, B waits
# for A, then sees A's result and is refused. Without them, both succeed.
#
# Scenarios: gift card double spend, store credit double spend, the same sale
# line refunded twice, the same string job charged twice, the last unit of
# stock sold twice with "block overselling" on, the same string job marked
# complete twice (which would use up its string twice), two string jobs
# entered for the last unit of a string with "block overselling" on, the same
# paid job's strings changed twice at once (charging the difference twice),
# a string change racing "Mark complete", a stock adjustment racing a sale of
# the last unit (block overselling on), and two registers receiving units with
# the same barcode at once, the same sold frame returned twice, the same
# demo frame lent twice, the same item exchanged twice, and a job's charge
# refunded while its strings are changed (which must queue, not deadlock),
# a demo lent while its customer is being made inactive, a racquet moved
# to another customer while a job is entered for it, two senders claiming
# the same queued customer message (it must be sent once), and a racquet being
# moved to an inactive customer when a job is entered for it, and a cash sale
# rung while its drawer is being closed (it's counted, or refused, never lost),
# a paid-out recorded while its drawer is being closed (likewise), and a sale
# rung while its day is being closed (it's in the day's report, or refused),
# and two paid-outs that each take the whole drawer (only one can), two
# deliveries checked in for the last open units on a purchase order (only one
# fits), a delivery checked in while its order is being cancelled, and a sale
# of a product while a delivery of it is being checked in (it mustn't wait),
# two registers scanning the same product into a stock count (both count),
# two registers starting a stock count at once (only one opens), a sale of a
# counted product while the count is being posted (it mustn't wait), a scan
# while the count is posted (refused), and a count posted twice at once, one
# import posted twice at once, and an import changing products a register is
# selling (which must queue, not deadlock). With a second store: the last one
# at each store sold at once, a job completed while it moves, a day closed while
# the other store sells, the last one sold while a transfer sends it, one frame
# on two transfers, two stores sending each other the same products, one
# transfer received twice, one received while an admin settles it, two
# stores' counts posted at once, and a transfer received during a count's post.
# Last, the same ticket sent twice at once (saved once).
#
# Usage:  ./scripts/test-concurrency.sh            (local stack from `supabase start`)
#         DB_URL=postgresql://... ./scripts/test-concurrency.sh
# It creates and then deletes test rows, so only the local database is accepted.
set -euo pipefail

DB_URL="${DB_URL:-postgresql://postgres:postgres@127.0.0.1:54322/postgres}"
source "$(dirname "$0")/lib/require-local-db.sh"
require_local_db "$DB_URL"
HOLD_SECONDS=2
psql_run() { psql "$DB_URL" -v ON_ERROR_STOP=1 -qAt "$@"; }

new_id() { psql_run -c "select gen_random_uuid()"; }
CATEGORY=$(new_id); PRODUCT=$(new_id); LAST_UNIT_PRODUCT=$(new_id); CUSTOMER=$(new_id)
GIFT_CARD=$(new_id); RACKET=$(new_id); JOB=$(new_id); RACKET_2=$(new_id); JOB_2=$(new_id)
RACKET_3=$(new_id); RACKET_4=$(new_id); LAST_STRING=$(new_id); STAFF=$(new_id); ADMIN_ID=$(new_id)
RACKET_5=$(new_id); RACKET_6=$(new_id); JOB_5=$(new_id); JOB_6=$(new_id); STRING_A=$(new_id); STRING_B=$(new_id)
RACKET_7=$(new_id); JOB_7=$(new_id); CUSTOMER_2=$(new_id); CUSTOMER_3=$(new_id); RACKET_8=$(new_id)
CUSTOMER_4=$(new_id); RACKET_9=$(new_id)
ADJUST_PRODUCT=$(new_id); UNIT_PRODUCT=$(new_id); RACQUET_CATEGORY=$(new_id); APPROVAL=$(new_id); HELD=$(new_id)
EASTSIDE=$(new_id); TWO_STORES=$(new_id); RACKET_10=$(new_id); JOB_10=$(new_id)
DRAWER=$(new_id); VENDOR=$(new_id); COUNT_PRODUCT=$(new_id)
TRANSFER_ITEM=$(new_id); TRANSFER_A=$(new_id); TRANSFER_B=$(new_id)
RUN_TAG="concurrency-$(date +%s)"
# "false" if the setting is somehow missing, so cleanup can always restore it.
ORIGINAL_BLOCK_OVERSELL=$(psql_run -c "select coalesce((select block_oversell from settings where id), false)::text")
ORIGINAL_DISCOUNT_CAP=$(psql_run -c "select coalesce((select staff_discount_cap from settings where id), 20)")
ORIGINAL_CASH_NEEDS_DRAWER=$(psql_run -c "select coalesce((select cash_needs_drawer from settings where id), true)::text")
ORIGINAL_TIME_ZONE=$(psql_run -c "select coalesce(quote_literal(time_zone), 'null') from settings where id")
RACE_DIR=$(mktemp -d)

cleanup() {
  psql_run <<SQL >/dev/null
    -- Putting back an empty time zone is refused once one is set (0115), so the
    -- check is set aside for this restore only.
    alter table settings disable trigger trg_settings_time_zone;
    update settings set block_oversell = ${ORIGINAL_BLOCK_OVERSELL}, staff_discount_cap = ${ORIGINAL_DISCOUNT_CAP},
                        cash_needs_drawer = ${ORIGINAL_CASH_NEEDS_DRAWER}, time_zone = ${ORIGINAL_TIME_ZONE} where id;
    alter table settings enable trigger trg_settings_time_zone;
    set client_min_messages = warning;
    drop trigger if exists trg_concurrency_pause on refunds;
    drop function if exists concurrency_test_pause();
    create temp table run_sales as
      select id from sales where customer_id = '${CUSTOMER}' or note = '${RUN_TAG}';
    delete from po_receipt_lines where po_receipt_id in (select r.id from po_receipts r
      join purchase_orders o on o.id = r.purchase_order_id where o.vendor_id = '${VENDOR}');
    delete from po_receipts     where purchase_order_id in (select id from purchase_orders where vendor_id = '${VENDOR}');
    delete from po_lines        where purchase_order_id in (select id from purchase_orders where vendor_id = '${VENDOR}');
    delete from purchase_orders where vendor_id = '${VENDOR}';
    delete from vendors         where id = '${VENDOR}';
    delete from notifications   where customer_id in ('${CUSTOMER}', '${CUSTOMER_2}', '${CUSTOMER_3}', '${CUSTOMER_4}');
    delete from customer_opt_in_changes where customer_id in ('${CUSTOMER}', '${CUSTOMER_2}', '${CUSTOMER_3}', '${CUSTOMER_4}');
    delete from demo_loans      where customer_id in ('${CUSTOMER}', '${CUSTOMER_2}');
    delete from exchanges       where sale_id in (select id from run_sales);
    delete from unit_status_changes where product_unit_id in (select id from product_units where product_id = '${UNIT_PRODUCT}');
    delete from refund_payments where refund_id in (select id from refunds where sale_id in (select id from run_sales));
    delete from refund_lines    where refund_id in (select id from refunds where sale_id in (select id from run_sales));
    update string_jobs set refund_id = null where refund_id in (select id from refunds where sale_id in (select id from run_sales));
    delete from refunds         where sale_id in (select id from run_sales);
    delete from gift_card_txns  where gift_card_id = '${GIFT_CARD}' or sale_id in (select id from run_sales);
    delete from store_credit_txns where customer_id = '${CUSTOMER}';
    -- A count's lines and its adjustments point at each other.
    update stock_count_lines set inventory_txn_id = null
     where stock_count_id in (select id from stock_counts where note = '${RUN_TAG}');
    delete from inventory_txns  where product_id in ('${PRODUCT}', '${LAST_UNIT_PRODUCT}', '${LAST_STRING}',
                                                     '${STRING_A}', '${STRING_B}', '${ADJUST_PRODUCT}', '${COUNT_PRODUCT}', '${TWO_STORES}',
                                                     '${TRANSFER_ITEM}', '${TRANSFER_A}', '${TRANSFER_B}');
    delete from stock_transfer_units where stock_transfer_id in (select id from stock_transfers where note = '${RUN_TAG}');
    delete from stock_transfer_lines where stock_transfer_id in (select id from stock_transfers where note = '${RUN_TAG}');
    delete from stock_transfers where note = '${RUN_TAG}';
    delete from stock_counts    where note = '${RUN_TAG}';
    delete from inventory_txns  where product_id in (select id from products where name = '${RUN_TAG}-import');
    delete from products        where name = '${RUN_TAG}-import';
    delete from import_batches  where source = '${RUN_TAG}';
    delete from discount_approvals where id = '${APPROVAL}';
    delete from held_tickets    where id = '${HELD}';
    delete from sale_payments   where sale_id in (select id from run_sales);
    delete from sale_lines      where sale_id in (select id from run_sales);
    delete from product_units   where product_id = '${UNIT_PRODUCT}';
    delete from string_jobs     where id in ('${JOB}', '${JOB_2}')
                                   or customer_racket_id in ('${RACKET_3}', '${RACKET_4}', '${RACKET_5}', '${RACKET_6}',
                                                             '${RACKET_7}', '${RACKET_8}', '${RACKET_9}', '${RACKET_10}');
    delete from sales           where id in (select id from run_sales);
    delete from day_closes      where closed_by is null and business_day = '${RACE_DAY:-1900-01-01}';
    delete from drawer_movements where drawer_session_id in (select id from drawer_sessions where drawer_id = '${DRAWER}');
    delete from drawer_sessions where drawer_id = '${DRAWER}';
    delete from drawers         where id = '${DRAWER}';
    delete from customer_rackets where id in ('${RACKET}', '${RACKET_2}', '${RACKET_3}', '${RACKET_4}',
                                             '${RACKET_5}', '${RACKET_6}', '${RACKET_7}', '${RACKET_8}', '${RACKET_9}', '${RACKET_10}');
    delete from gift_cards      where id = '${GIFT_CARD}';
    delete from customers       where id in ('${CUSTOMER}', '${CUSTOMER_2}', '${CUSTOMER_3}', '${CUSTOMER_4}');
    delete from products        where id in ('${PRODUCT}', '${LAST_UNIT_PRODUCT}', '${LAST_STRING}',
                                             '${STRING_A}', '${STRING_B}', '${ADJUST_PRODUCT}', '${UNIT_PRODUCT}',
                                             '${COUNT_PRODUCT}', '${TWO_STORES}', '${TRANSFER_ITEM}', '${TRANSFER_A}', '${TRANSFER_B}');
    delete from categories      where id in ('${CATEGORY}', '${RACQUET_CATEGORY}');
    delete from day_closes      where location_id = '${EASTSIDE}';
    delete from locations       where id = '${EASTSIDE}' or name like '${RUN_TAG} %';
    delete from profiles        where id in ('${STAFF}', '${ADMIN_ID}');
    delete from auth.users      where id in ('${STAFF}', '${ADMIN_ID}');
SQL
  rm -rf "$RACE_DIR"
}
trap cleanup EXIT

# Every race below spends one $20 item plus tax.
TAX_RATE=$(psql_run -c "select tax_rate from settings where id")
SPEND_TOTAL=$(psql_run -c "select round(20 * (1 + ${TAX_RATE} / 100.0), 2)")

# Fixtures: a gift card and store credit each holding exactly one item's total,
# a $20 product with plenty of stock, a product with exactly one unit, an
# unpaid $30 string job, a second job strung with the $20 product, a string
# with exactly one unit, and a temporary staff account (string jobs entered by
# a signed-in user are checked for availability).
# The races take cash without a drawer; the drawer race turns the check back on.
psql_run -c "update settings set cash_needs_drawer = false where id" >/dev/null
# A close left by a run that was stopped partway (real closes always have a
# staff member; this script's have none) would block today's races.
psql_run -c "delete from day_closes where closed_by is null" >/dev/null
psql_run <<SQL >/dev/null
  insert into categories (id, name) values ('${CATEGORY}', '${RUN_TAG}');
  insert into products (id, category_id, name, sell_price) values
    ('${PRODUCT}', '${CATEGORY}', 'Concurrency item', 20),
    ('${LAST_UNIT_PRODUCT}', '${CATEGORY}', 'Last unit', 20);
  insert into inventory_txns (txn_type, product_id, qty) values
    ('receive', '${PRODUCT}', 100), ('receive', '${LAST_UNIT_PRODUCT}', 1);
  insert into customers (id, first_name, last_name) values ('${CUSTOMER}', 'Concurrency', 'Test');
  insert into gift_cards (id, code) values ('${GIFT_CARD}', '${RUN_TAG}');
  insert into gift_card_txns (gift_card_id, amount, reason) values ('${GIFT_CARD}', ${SPEND_TOTAL}, 'load');
  insert into store_credit_txns (customer_id, amount, reason) values ('${CUSTOMER}', ${SPEND_TOTAL}, 'fixture');
  insert into customer_rackets (id, customer_id, model) values ('${RACKET}', '${CUSTOMER}', 'Frame');
  insert into string_jobs (id, customer_racket_id, price) values ('${JOB}', '${RACKET}', 30);
  insert into customer_rackets (id, customer_id, model) values ('${RACKET_2}', '${CUSTOMER}', 'Second frame');
  -- Jobs that get marked complete need a stringer (0051).
  insert into string_jobs (id, customer_racket_id, main_product_id, price, strung_by)
  values ('${JOB_2}', '${RACKET_2}', '${PRODUCT}', 30, 'Concurrency');
  insert into customer_rackets (id, customer_id, model) values
    ('${RACKET_3}', '${CUSTOMER}', 'Third frame'), ('${RACKET_4}', '${CUSTOMER}', 'Fourth frame');
  insert into products (id, category_id, brand, name, sell_price, attributes)
  select '${LAST_STRING}', id, 'Concurrency', '${RUN_TAG}', 20, '{"color":"Black","gauge":"17"}'
    from categories where name = 'Strings';
  insert into inventory_txns (txn_type, product_id, qty) values ('receive', '${LAST_STRING}', 1);
  insert into auth.users (id, email, aud, role)
  values ('${STAFF}', '${RUN_TAG}@concurrency.test', 'authenticated', 'authenticated');
  update profiles set role = 'staff' where id = '${STAFF}';
  insert into auth.users (id, email, aud, role)
  values ('${ADMIN_ID}', '${RUN_TAG}-admin@concurrency.test', 'authenticated', 'authenticated');
  update profiles set role = 'admin' where id = '${ADMIN_ID}';
  -- Two paid jobs on 20-dollar strings, for the string-change races.
  insert into products (id, category_id, brand, name, sell_price, attributes)
  select v.id, c.id, 'Concurrency', v.name, v.price, '{"color":"Black","gauge":"17"}'
    from categories c,
         (values ('${STRING_A}'::uuid, '${RUN_TAG} A', 20), ('${STRING_B}'::uuid, '${RUN_TAG} B', 30)) v(id, name, price)
   where c.name = 'Strings';
  insert into inventory_txns (txn_type, product_id, qty) values ('receive', '${STRING_A}', 10), ('receive', '${STRING_B}', 10);
  insert into customer_rackets (id, customer_id, model) values
    ('${RACKET_5}', '${CUSTOMER}', 'Fifth frame'), ('${RACKET_6}', '${CUSTOMER}', 'Sixth frame');
  insert into string_jobs (id, customer_racket_id, main_product_id, cross_product_id, main_tension, cross_tension, price, strung_by) values
    ('${JOB_5}', '${RACKET_5}', '${STRING_A}', '${STRING_A}', 52, 52, 20, null),
    ('${JOB_6}', '${RACKET_6}', '${STRING_A}', '${STRING_A}', 52, 52, 20, 'Concurrency');
  -- One unit of a counted product (adjust vs sale), and a unit-tracked product.
  insert into products (id, category_id, name, sell_price) values ('${ADJUST_PRODUCT}', '${CATEGORY}', 'Adjust race', 20);
  insert into inventory_txns (txn_type, product_id, qty) values ('receive', '${ADJUST_PRODUCT}', 1);
  insert into categories (id, name, serialized_default) values ('${RACQUET_CATEGORY}', '${RUN_TAG} units', true);
  insert into products (id, category_id, name, sell_price) values ('${UNIT_PRODUCT}', '${RACQUET_CATEGORY}', 'Unit race', 200);
  -- A product to count (stock counts, 0131).
  insert into products (id, category_id, name, sell_price, barcode)
  values ('${COUNT_PRODUCT}', '${CATEGORY}', 'Count race', 20, '${RUN_TAG}-count');
  insert into inventory_txns (txn_type, product_id, qty) values ('receive', '${COUNT_PRODUCT}', 5);
SQL

# Wait until session A (started with PGAPPNAME=$1, process $2) has run its
# statement and is holding its transaction open in pg_sleep, so B really
# starts second. Gives up (returns 1) if A ends first or after 10 seconds,
# rather than racing on a guess.
wait_until_holding() {
  for _ in $(seq 1 100); do
    [[ "$(psql_run -c "select exists (select 1 from pg_stat_activity
                                      where application_name = '$1' and wait_event = 'PgSleep')")" == "t" ]] && return 0
    kill -0 "$2" 2>/dev/null || break
    sleep 0.1
  done
  echo "Session A ($1) never reached its hold; this race wasn't run." >&2
  return 1
}

# Run a statement in two sessions (or a second statement in session B): A holds
# its transaction open while B starts. Prints how many of the two succeeded.
race() {
  local statement="$1" statement_b="${2:-$1}" successes=0 session_a="race-a-$$-$RANDOM"
  ( PGAPPNAME="$session_a" psql "$DB_URL" -qAt -v ON_ERROR_STOP=1 \
      -c "begin; ${statement}; select pg_sleep(${HOLD_SECONDS}); commit;" >/dev/null 2>&1 \
      && echo ok > "$RACE_DIR/a" ) &
  if ! wait_until_holding "$session_a" $!; then
    wait
    rm -f "$RACE_DIR/a"
    echo "not run"
    return
  fi
  psql "$DB_URL" -qAt -v ON_ERROR_STOP=1 -c "begin; ${statement_b}; commit;" >/dev/null 2>&1 && echo ok > "$RACE_DIR/b"
  wait
  [[ -f "$RACE_DIR/a" ]] && successes=$((successes + 1))
  [[ -f "$RACE_DIR/b" ]] && successes=$((successes + 1))
  rm -f "$RACE_DIR/a" "$RACE_DIR/b"
  echo "$successes"
}

failures=0
check() {
  local name="$1" successes="$2" detail="$3"
  if [[ "$successes" == "1" ]]; then
    echo "ok     - ${name} (${detail})"
  else
    echo "FAILED - ${name}: ${successes} of 2 concurrent attempts succeeded (${detail})"
    failures=$((failures + 1))
  fi
}

# 1. Gift card: two sales each try to spend the card's whole balance.
n=$(race "select record_sale('[{\"product_id\":\"${PRODUCT}\",\"qty\":1,\"unit_price\":20}]'::jsonb, null,
  '[{\"method\":\"gift_card\",\"amount\":${SPEND_TOTAL},\"gift_card_id\":\"${GIFT_CARD}\"}]'::jsonb, '${RUN_TAG}')")
check "gift card spent by two registers at once" "$n" \
  "balance now $(psql_run -c "select balance from gift_card_balance where gift_card_id = '${GIFT_CARD}'")"

# 2. Store credit: two sales each try to spend the customer's whole credit.
n=$(race "select record_sale('[{\"product_id\":\"${PRODUCT}\",\"qty\":1,\"unit_price\":20}]'::jsonb, '${CUSTOMER}',
  '[{\"method\":\"store_credit\",\"amount\":${SPEND_TOTAL}}]'::jsonb, null)")
check "store credit spent by two registers at once" "$n" \
  "balance now $(psql_run -c "select balance from customer_store_credit where customer_id = '${CUSTOMER}'")"

# 3. Refund: two refunds of the only unit on a sale line.
SALE=$(psql_run -c "select record_sale('[{\"product_id\":\"${PRODUCT}\",\"qty\":1,\"unit_price\":20}]'::jsonb, null,
  '[{\"method\":\"cash\",\"amount\":${SPEND_TOTAL}}]'::jsonb, '${RUN_TAG}')")
LINE=$(psql_run -c "select id from sale_lines where sale_id = '${SALE}'")
n=$(race "select record_refund('${SALE}', '[{\"sale_line_id\":\"${LINE}\",\"qty\":1}]'::jsonb,
  '[{\"method\":\"cash\",\"amount\":${SPEND_TOTAL}}]'::jsonb, null, null)")
check "one sold item refunded by two registers at once" "$n" \
  "$(psql_run -c "select coalesce(sum(qty), 0) from refund_lines where sale_line_id = '${LINE}'") of 1 returned"

# 4. String job: two tickets charge the same job (stringing tax may apply).
JOB_TOTAL=$(psql_run -c "select 30 + case when tax_stringing then round(30 * tax_rate / 100.0, 2) else 0 end from settings where id")
n=$(race "select record_sale('[{\"string_job_id\":\"${JOB}\",\"qty\":1,\"unit_price\":30}]'::jsonb, null,
  '[{\"method\":\"cash\",\"amount\":${JOB_TOTAL}}]'::jsonb, '${RUN_TAG}')")
check "one string job charged by two registers at once" "$n" \
  "$(psql_run -c "select count(*) from sale_lines where string_job_id = '${JOB}'") charge(s) recorded"

# 5. Last unit with overselling blocked: two sales of the only unit.
psql_run -c "update settings set block_oversell = true where id" >/dev/null
n=$(race "select record_sale('[{\"product_id\":\"${LAST_UNIT_PRODUCT}\",\"qty\":1,\"unit_price\":20}]'::jsonb, null,
  '[{\"method\":\"cash\",\"amount\":${SPEND_TOTAL}}]'::jsonb, '${RUN_TAG}')")
check "last unit sold by two registers at once (block overselling on)" "$n" \
  "on hand now $(psql_run -c "select on_hand from product_stock where product_id = '${LAST_UNIT_PRODUCT}'")"

# 6. String job: two clicks of "Mark complete" on the same job.
n=$(race "select advance_string_job('${JOB_2}', 'complete')")
check "one string job completed twice at once" "$n" \
  "$(psql_run -c "select count(*) from inventory_txns where product_id = '${PRODUCT}' and txn_type = 'consume'") string use(s) recorded"

# 7. Last unit of a string: two registers enter jobs (different racquets) for it
#    as a signed-in staff member, with overselling blocked.
psql_run -c "update settings set block_oversell = true where id" >/dev/null
AS_STAFF="select set_config('request.jwt.claim.sub', '${STAFF}', true),
  set_config('request.jwt.claims', '{\"sub\":\"${STAFF}\",\"role\":\"authenticated\"}', true);
  set local role authenticated"
enter_job() {
  echo "${AS_STAFF}; insert into string_jobs (customer_racket_id, main_product_id, cross_product_id,
    main_tension, cross_tension, price) values ('$1', '${LAST_STRING}', '${LAST_STRING}', 52, 52, 30)"
}
n=$(race "$(enter_job "${RACKET_3}")" "$(enter_job "${RACKET_4}")")
check "last unit of a string set aside by two registers at once (block overselling on)" "$n" \
  "$(psql_run -c "select count(*) from string_jobs where main_product_id = '${LAST_STRING}'") job(s) entered"

# 8. The same paid job's strings changed to dearer ones by two registers at once:
#    the difference is charged once; the second sees the new strings and is refused.
for job in "${JOB_5}" "${JOB_6}"; do
  total=$(psql_run -c "select 20 + case when tax_stringing then round(20 * tax_rate / 100.0, 2) else 0 end from settings where id")
  psql_run -c "select record_sale('[{\"string_job_id\":\"${job}\",\"qty\":1,\"unit_price\":20}]'::jsonb,
    '${CUSTOMER}', '[{\"method\":\"cash\",\"amount\":${total}}]'::jsonb, '${RUN_TAG}')" >/dev/null
done
change_strings() {
  local total
  total=$(psql_run -c "select string_change_quote('$1', '${STRING_B}', '${STRING_B}')->>'total'")
  echo "${AS_STAFF}; select change_paid_string_job('$1', '${STRING_B}', '${STRING_B}', 52, 52,
    '[{\"method\":\"cash\",\"amount\":${total}}]'::jsonb)"
}
n=$(race "$(change_strings "${JOB_5}")")
check "one paid job's strings changed by two registers at once" "$n" \
  "$(psql_run -c "select count(*) from sale_lines where string_job_id = '${JOB_5}' and kind = 'string_change'") difference charge(s) recorded"

# 9. A string change racing "Mark complete" on the same job: whichever goes
#    first, the string used up must be the job's final string.
( PGAPPNAME="race-change-$$" psql "$DB_URL" -qAt -v ON_ERROR_STOP=1 \
    -c "begin; $(change_strings "${JOB_6}"); select pg_sleep(${HOLD_SECONDS}); commit;" >/dev/null 2>&1 ) &
wait_until_holding "race-change-$$" $! || failures=$((failures + 1))
psql "$DB_URL" -qAt -v ON_ERROR_STOP=1 \
  -c "begin; ${AS_STAFF}; select advance_string_job('${JOB_6}', 'complete'); commit;" >/dev/null 2>&1 || true
wait
consistent=$(psql_run -c "select (select status from string_jobs where id = '${JOB_6}') = 'complete'
  and (select array_agg(distinct product_id) from inventory_txns
        where txn_type = 'consume' and product_id in ('${STRING_A}', '${STRING_B}')
          and created_at > now() - interval '1 minute')
      = array[(select main_product_id from string_jobs where id = '${JOB_6}')]")
check "a string change racing \"Mark complete\"" "$([[ "$consistent" == "t" ]] && echo 1 || echo 0)" \
  "job strung with $(psql_run -c "select p.name from string_jobs j join products p on p.id = j.main_product_id where j.id = '${JOB_6}'")"

# 10. With overselling blocked, a sale of the only unit is in progress when a
#     "−1" stock adjustment runs: one goes through, and stock never goes below
#     zero. (Adjustment first is serialized by the product's foreign key anyway;
#     this order needs adjust_stock's own lock.)
psql_run -c "update settings set block_oversell = true where id" >/dev/null
SALE_TOTAL=$(psql_run -c "select round(20 * (1 + tax_rate / 100.0), 2) from settings where id")
n=$(race "${AS_STAFF}; select record_sale('[{\"product_id\":\"${ADJUST_PRODUCT}\",\"qty\":1,\"unit_price\":20}]'::jsonb,
            null, '[{\"method\":\"cash\",\"amount\":${SALE_TOTAL}}]'::jsonb, '${RUN_TAG}')" \
         "${AS_STAFF}; select adjust_stock('${ADJUST_PRODUCT}', -1, 'count')")
check "a stock adjustment racing a sale of the last unit (block overselling on)" "$n" \
  "on hand now $(psql_run -c "select on_hand from product_stock where product_id = '${ADJUST_PRODUCT}'")"

# 11. Two registers receive a unit with the same new barcode at once, one as
#     UPC-A (12 digits) and one as EAN-13 (a leading 0). The unique index alone
#     can't see these are the same code; the barcode lock must.
UPC=$(printf '9%011d' "$(( $(date +%s) % 100000000000 ))")
n=$(race "select receive_units('${UNIT_PRODUCT}', '[\"${UPC}\"]'::jsonb)" \
         "select receive_units('${UNIT_PRODUCT}', '[\"0${UPC}\"]'::jsonb)")
check "one unit barcode (UPC-A vs EAN-13) received by two registers at once" "$n" \
  "$(psql_run -c "select count(*) from product_units where barcode in ('${UPC}', '0${UPC}')") unit(s) with that code"

# 12. One admin approval for a discount over the staff limit, used by two
#     registers at once: one sale goes through, and the approval names it.
psql_run -c "update settings set staff_discount_cap = 20, block_oversell = false where id" >/dev/null
psql_run -c "insert into discount_approvals (id, approved_by, max_percent) values ('${APPROVAL}', '${STAFF}', 60)" >/dev/null
HALF_TOTAL=$(psql_run -c "select round(10 * (1 + ${TAX_RATE} / 100.0), 2)")
n=$(race "${AS_STAFF}; select record_sale('[{\"product_id\":\"${PRODUCT}\",\"qty\":1,\"unit_price\":20,
            \"discount\":0.5,\"discount_reason\":\"Damaged\"}]'::jsonb,
            null, '[{\"method\":\"cash\",\"amount\":${HALF_TOTAL}}]'::jsonb, '${RUN_TAG}', null, '${APPROVAL}')")
check "one discount approval used by two registers at once" "$n" \
  "$(psql_run -c "select count(*) from sales where discount_approved_by = '${STAFF}' and note = '${RUN_TAG}'") sale(s) approved"

# 13. One held ticket recalled at two registers at once: one gets it.
psql_run -c "insert into held_tickets (id, name, ticket, held_by, expires_at)
  values ('${HELD}', '${RUN_TAG}', '{\"lines\":[{\"key\":\"k\",\"qty\":1}]}', '${STAFF}', now() + interval '1 hour')" >/dev/null
n=$(race "${AS_STAFF}; select recall_held_ticket('${HELD}')")
check "one held ticket recalled at two registers at once" "$n" \
  "$(psql_run -c "select count(*) from held_tickets where id = '${HELD}'") left on hold"

# 14. One sold racquet frame returned at two registers at once: one return
#     goes through and the frame is back in stock once (0070).
FRAME_CODE="${RUN_TAG}-frame"
psql_run -c "select receive_units('${UNIT_PRODUCT}', '[\"${FRAME_CODE}\"]'::jsonb)" >/dev/null
FRAME=$(psql_run -c "select id from product_units where barcode = '${FRAME_CODE}'")
FRAME_TOTAL=$(psql_run -c "select round(200 * (1 + ${TAX_RATE} / 100.0), 2)")
FRAME_SALE=$(psql_run -c "select record_sale('[{\"product_id\":\"${UNIT_PRODUCT}\",\"product_unit_id\":\"${FRAME}\",
  \"qty\":1,\"unit_price\":200}]'::jsonb, null, '[{\"method\":\"cash\",\"amount\":${FRAME_TOTAL}}]'::jsonb, '${RUN_TAG}')")
FRAME_LINE=$(psql_run -c "select id from sale_lines where sale_id = '${FRAME_SALE}'")
n=$(race "select record_refund('${FRAME_SALE}', '[{\"sale_line_id\":\"${FRAME_LINE}\",\"qty\":1}]'::jsonb,
  '[{\"method\":\"cash\",\"amount\":${FRAME_TOTAL}}]'::jsonb, null, null)")
check "one racquet frame returned by two registers at once" "$n" \
  "$(psql_run -c "select status || ', ' || (select count(*) from unit_status_changes where product_unit_id = '${FRAME}' and from_status = 'sold') || ' return(s) in its history' from product_units where id = '${FRAME}'")"

# 15. One demo frame lent at two registers at once: one loan goes out, the
#     other register is told it's already out (0071).
DEMO_CODE="${RUN_TAG}-demo"
psql_run -c "select receive_units('${UNIT_PRODUCT}', '[\"${DEMO_CODE}\"]'::jsonb)" >/dev/null
DEMO=$(psql_run -c "select id from product_units where barcode = '${DEMO_CODE}'")
psql_run -c "select set_unit_status('${DEMO}', 'demo', 'Demo fleet')" >/dev/null
n=$(race "select check_out_demo('${DEMO}', '${CUSTOMER}')")
check "one demo frame lent by two registers at once" "$n" \
  "$(psql_run -c "select count(*) || ' loan(s), frame ' || (select status from product_units where id = '${DEMO}') from demo_loans where product_unit_id = '${DEMO}'")"

# 16. One sold item exchanged at two registers at once: one exchange goes
#     through, the other is told the item is already returned (0077).
SWAP_TOTAL=$(psql_run -c "select round(20 * (1 + ${TAX_RATE} / 100.0), 2)")
SWAP_SALE=$(psql_run -c "select record_sale('[{\"product_id\":\"${PRODUCT}\",\"qty\":1,\"unit_price\":20}]'::jsonb,
  '${CUSTOMER}', '[{\"method\":\"cash\",\"amount\":${SWAP_TOTAL}}]'::jsonb, '${RUN_TAG}')")
SWAP_LINE=$(psql_run -c "select id from sale_lines where sale_id = '${SWAP_SALE}'")
n=$(race "select record_exchange('${SWAP_SALE}', '[{\"sale_line_id\":\"${SWAP_LINE}\",\"qty\":1}]'::jsonb,
  '[{\"product_id\":\"${PRODUCT}\",\"qty\":1,\"unit_price\":20}]'::jsonb, '${CUSTOMER}', '[]'::jsonb, '[]'::jsonb, null)")
check "one sold item exchanged by two registers at once" "$n" \
  "$(psql_run -c "select count(*) from exchanges e join refunds r on r.id = e.refund_id where r.sale_id = '${SWAP_SALE}'") exchange(s)"

# 17. A paid job's charge refunded at one register while its strings are
#     changed to cheaper ones at another (0079). The string change locks the
#     job, then its sales; the refund must take them in the same order, or the
#     two stop with "deadlock detected". A test-only pause after the refund's
#     row is written holds the refund open just after its first locks.
psql_run <<SQL >/dev/null
  insert into customer_rackets (id, customer_id, model) values ('${RACKET_7}', '${CUSTOMER}', 'Seventh frame');
  insert into string_jobs (id, customer_racket_id, main_product_id, cross_product_id, main_tension, cross_tension, price)
  values ('${JOB_7}', '${RACKET_7}', '${STRING_B}', '${STRING_B}', 52, 52, 30);
  create function concurrency_test_pause() returns trigger language plpgsql as \$\$
  begin
    if current_setting('acestock.concurrency_pause', true) = 'on' then perform pg_sleep(${HOLD_SECONDS}); end if;
    return new;
  end;
  \$\$;
  create trigger trg_concurrency_pause after insert on refunds for each row execute function concurrency_test_pause();
SQL
JOB_7_TOTAL=$(psql_run -c "select 30 + case when tax_stringing then round(30 * tax_rate / 100.0, 2) else 0 end from settings where id")
JOB_7_SALE=$(psql_run -c "select record_sale('[{\"string_job_id\":\"${JOB_7}\",\"qty\":1,\"unit_price\":30}]'::jsonb,
  '${CUSTOMER}', '[{\"method\":\"cash\",\"amount\":${JOB_7_TOTAL}}]'::jsonb, '${RUN_TAG}')")
JOB_7_LINE=$(psql_run -c "select id from sale_lines where sale_id = '${JOB_7_SALE}'")
GIVE_BACK=$(psql_run -c "select abs((string_change_quote('${JOB_7}', '${STRING_A}', '${STRING_A}')->>'total')::numeric)")
( PGAPPNAME="race-refund-$$" psql "$DB_URL" -qAt -v ON_ERROR_STOP=1 -c "begin;
    select set_config('acestock.concurrency_pause', 'on', true);
    select record_refund('${JOB_7_SALE}', '[{\"sale_line_id\":\"${JOB_7_LINE}\",\"qty\":1}]'::jsonb,
      '[{\"method\":\"cash\",\"amount\":${JOB_7_TOTAL}}]'::jsonb, null, null);
    commit;" > "$RACE_DIR/refund" 2>&1 ) &
wait_until_holding "race-refund-$$" $! || failures=$((failures + 1))
psql "$DB_URL" -qAt -v ON_ERROR_STOP=1 -c "begin; ${AS_STAFF};
  select change_paid_string_job('${JOB_7}', '${STRING_A}', '${STRING_A}', 52, 52,
    '[{\"method\":\"cash\",\"amount\":${GIVE_BACK}}]'::jsonb); commit;" > "$RACE_DIR/change" 2>&1 || true
wait
JOB_7_REFUNDS=$(psql_run -c "select count(*) from refunds where sale_id = '${JOB_7_SALE}'")
if grep -qi "deadlock" "$RACE_DIR/refund" "$RACE_DIR/change"; then
  check "a job's charge refunded while its strings change" 0 "deadlock detected"
elif [[ "$JOB_7_REFUNDS" -lt 1 ]] || grep -qi "error" "$RACE_DIR/refund"; then
  check "a job's charge refunded while its strings change" 0 "the refund failed: $(head -c 200 "$RACE_DIR/refund")"
else
  check "a job's charge refunded while its strings change" 1 \
    "no deadlock; refund recorded, job $(psql_run -c "select status from string_jobs where id = '${JOB_7}'")"
fi

# 18. A customer made inactive at one register while a demo is lent to them
#     at another (0080): the demo waits for the deactivation and is refused,
#     so no inactive customer has a demo out.
psql_run -c "insert into customers (id, first_name, last_name) values ('${CUSTOMER_2}', 'Concurrency', 'Leaving')" >/dev/null
DEMO_2_CODE="${RUN_TAG}-demo-2"
psql_run -c "select receive_units('${UNIT_PRODUCT}', '[\"${DEMO_2_CODE}\"]'::jsonb)" >/dev/null
DEMO_2=$(psql_run -c "select id from product_units where barcode = '${DEMO_2_CODE}'")
psql_run -c "select set_unit_status('${DEMO_2}', 'demo', 'Demo fleet')" >/dev/null
n=$(race "${AS_STAFF}; select set_customer_active('${CUSTOMER_2}', false, 'Moved away')" \
         "select check_out_demo('${DEMO_2}', '${CUSTOMER_2}')")
check "a demo lent while its customer is made inactive" "$n" \
  "$(psql_run -c "select case when is_active then 'active' else 'inactive' end || ' with ' ||
    (select count(*) from demo_loans where customer_id = '${CUSTOMER_2}' and back_at is null) || ' demo(s) out'
    from customers where id = '${CUSTOMER_2}'")"

# 19. A job entered for a racquet at one register while the racquet is moved
#     to another customer at the other: the move waits for the job (the new
#     job locks its racquet, guard_string_job_racket 0042) and is refused
#     (guard_racket_owner 0080), so no racquet has a job open under someone else.
psql_run <<SQL >/dev/null
  insert into customers (id, first_name, last_name) values ('${CUSTOMER_3}', 'Concurrency', 'Taker');
  insert into customer_rackets (id, customer_id, model) values ('${RACKET_8}', '${CUSTOMER}', 'Eighth frame');
SQL
n=$(race "${AS_STAFF}; insert into string_jobs (customer_racket_id, main_product_id, cross_product_id, main_tension,
           cross_tension, price) values ('${RACKET_8}', '${STRING_A}', '${STRING_A}', 52, 52, 20)" \
         "update customer_rackets set customer_id = '${CUSTOMER_3}' where id = '${RACKET_8}'")
check "a racquet moved while a job is entered for it" "$n" \
  "$(psql_run -c "select 'racquet with ' || case when customer_id = '${CUSTOMER}' then 'its owner' else 'the other customer' end ||
    ', ' || (select count(*) from string_jobs where customer_racket_id = '${RACKET_8}' and status = 'entered') || ' job(s) open'
    from customer_rackets where id = '${RACKET_8}'")"

# 20. Two senders claim the same queued message (0086, 0088): it's claimed, so
#     sent, only once (claim_notifications takes rows FOR UPDATE SKIP LOCKED).
#     A receipt email, so the ready-message checks (0088) don't come into it.
NOTE_ID=$(psql_run -c "insert into notifications (kind, channel, customer_id, to_address, subject, body)
  values ('receipt', 'email', '${CUSTOMER}', 'race@example.com', 'Receipt', '${RUN_TAG}') returning id")
claim_one="do \$\$ begin
  if not exists (select 1 from claim_notifications(p_id => '${NOTE_ID}')) then
    raise exception 'not claimed';
  end if; end \$\$"
n=$(race "${claim_one}")
check "one customer message claimed by two senders at once" "$n" \
  "$(psql_run -c "select status || ', ' || attempts || ' attempt(s)' from notifications where id = '${NOTE_ID}'")"

# 21. The other order from 19 (0091): the racquet is being moved to an
#     inactive customer when a job is entered for it. The job waits for the
#     move (guard_active_customer locks the racquet before reading its owner)
#     and is refused, so no job is open under an inactive customer.
psql_run <<SQL >/dev/null
  insert into customers (id, first_name, last_name) values ('${CUSTOMER_4}', 'Concurrency', 'Gone');
  insert into customer_rackets (id, customer_id, model) values ('${RACKET_9}', '${CUSTOMER}', 'Ninth frame');
SQL
psql_run -c "${AS_STAFF}; select set_customer_active('${CUSTOMER_4}', false, 'Moved away')" >/dev/null
n=$(race "update customer_rackets set customer_id = '${CUSTOMER_4}' where id = '${RACKET_9}'" \
         "${AS_STAFF}; insert into string_jobs (customer_racket_id, main_product_id, cross_product_id, main_tension,
           cross_tension, price) values ('${RACKET_9}', '${STRING_A}', '${STRING_A}', 52, 52, 20)")
check "a job entered while its racquet moves to an inactive customer" "$n" \
  "$(psql_run -c "select 'racquet with ' || case when r.customer_id = '${CUSTOMER_4}' then 'the inactive customer' else 'its owner' end ||
    ', ' || (select count(*) from string_jobs where customer_racket_id = '${RACKET_9}' and status = 'entered') || ' job(s) open'
    from customer_rackets r where r.id = '${RACKET_9}'")"

# 22. A cash sale rung while its drawer is being closed (0109): the sale waits
#     for the close and is refused (the drawer is no longer open), so the
#     closing count's expected cash never misses a sale.
psql_run <<SQL >/dev/null
  update settings set cash_needs_drawer = true, time_zone = coalesce(time_zone, 'UTC') where id;
  insert into drawers (id, name) values ('${DRAWER}', '${RUN_TAG}');
  select open_drawer('${DRAWER}', '{"20": 5}');
SQL
DRAWER_HEADER="select set_config('request.headers', '{\"x-acestock-drawer\":\"${DRAWER}\"}', true)"
n=$(race "select close_drawer((select id from drawer_sessions where drawer_id = '${DRAWER}'), '{\"20\": 5}')" \
         "${DRAWER_HEADER}; select record_sale('[{\"product_id\":\"${PRODUCT}\",\"qty\":1,\"unit_price\":20}]'::jsonb, null,
           '[{\"method\":\"cash\",\"amount\":${SPEND_TOTAL}}]'::jsonb, '${RUN_TAG}')")
check "a cash sale rung while its drawer is closed" "$n" \
  "$(psql_run -c "select 'expected ' || expected_cash || ', ' || (select count(*) from sales where drawer_session_id = ds.id) ||
    ' sale(s) in the drawer' from drawer_sessions ds where drawer_id = '${DRAWER}'")"

# 23. A paid-out recorded while its drawer is being closed (0110): it waits
#     for the close and is refused, so the closing count never misses it.
psql_run -c "select open_drawer('${DRAWER}', '{\"20\": 5}')" >/dev/null
n=$(race "select close_drawer((select id from drawer_sessions where drawer_id = '${DRAWER}' and closed_at is null), '{\"20\": 5}')" \
         "select record_drawer_movement((select id from drawer_sessions where drawer_id = '${DRAWER}' and closed_at is null),
           'paid_out', 5, '${RUN_TAG}')")
check "a paid-out recorded while its drawer is closed" "$n" \
  "$(psql_run -c "select count(*) || ' paid-out(s) on the closed drawer' from drawer_movements m
    join drawer_sessions ds on ds.id = m.drawer_session_id where ds.drawer_id = '${DRAWER}'")"

# 25. Two paid-outs at once, each for everything the drawer should hold
#     (0113): they take the drawer one at a time, so the second is refused.
psql_run -c "select open_drawer('${DRAWER}', '{\"20\": 5}')" >/dev/null
PAY_OUT_ALL="select record_drawer_movement((select id from drawer_sessions where drawer_id = '${DRAWER}' and closed_at is null),
  'paid_out', 100, '${RUN_TAG}')"
n=$(race "${PAY_OUT_ALL}")
check "two paid-outs that each empty the drawer" "$n" \
  "$(psql_run -c "select 'expected ' || expected_cash from drawer_cash_summary(
     (select id from drawer_sessions where drawer_id = '${DRAWER}' and closed_at is null))")"
psql_run -c "select close_drawer((select id from drawer_sessions where drawer_id = '${DRAWER}' and closed_at is null), '{}')" >/dev/null

# 24. A sale rung while its day is being closed (0112): it waits for the close
#     and is refused, so the Z report never misses a sale of that day. It has to
#     close today (only today can still take a sale), so it runs only when
#     today isn't already closed by someone, and the cleanup removes its close
#     (a close made here has no closed_by; a real one always does).
RACE_DAY=$(psql_run -c "select shop_day(now())")
if [[ "$(psql_run -c "select exists (select 1 from day_closes where business_day = '${RACE_DAY}' and reopened_at is null)")" == "t" ]]; then
  echo "skip   - a sale rung while its day is closed: today (${RACE_DAY}) is already closed on this database"
else
n=$(race "select close_day('${RACE_DAY}')" \
         "select record_sale('[{\"product_id\":\"${PRODUCT}\",\"qty\":1,\"unit_price\":20}]'::jsonb, null,
           '[{\"method\":\"credit\",\"amount\":${SPEND_TOTAL}}]'::jsonb, '${RUN_TAG}')")
check "a sale rung while its day is closed" "$n" \
  "$(psql_run -c "select (select count(*) from day_closes where business_day = '${RACE_DAY}' and reopened_at is null) ||
    ' close(s), ' || (select count(*) from sales where note = '${RUN_TAG}' and payment_method = 'credit'
                       and (sold_at at time zone (select time_zone from settings where id))::date = '${RACE_DAY}') ||
    ' card sale(s) that day'")"
# Reopen today straight away (this run's close only), so later races can sell.
psql_run -c "delete from day_closes where closed_by is null and business_day = '${RACE_DAY}'" >/dev/null
fi

# 26. Two deliveries checked in at once, each for every unit still open on
#     the order (0121): the order is locked while one is checked in, so the
#     other sees nothing left open and is refused.
psql_run -c "insert into vendors (id, name) values ('${VENDOR}', '${RUN_TAG}')" >/dev/null
new_sent_order() {
  local po
  po=$(psql_run -c "select save_purchase_order(null, '${VENDOR}',
    '[{\"product_id\":\"${PRODUCT}\",\"qty\":4,\"unit_cost\":5}]'::jsonb, null)" | head -1)
  psql_run -c "select set_purchase_order_status('${po}', 'send')" >/dev/null
  echo "$po"
}
PO_1=$(new_sent_order)
RECEIVE_ALL="select receive_purchase_order('${PO_1}',
  jsonb_build_array(jsonb_build_object('po_line_id', (select id from po_lines where purchase_order_id = '${PO_1}'), 'qty', 4)), null)"
n=$(race "${RECEIVE_ALL}")
check "two deliveries for the last open units of an order" "$n" \
  "$(psql_run -c "select qty_received || ' of ' || qty_ordered || ' received' from po_lines where purchase_order_id = '${PO_1}'")"

# 27. A delivery checked in while its order is being cancelled (0121): one
#     waits for the other, so an order is never cancelled with stock taken in.
PO_2=$(new_sent_order)
n=$(race "select set_purchase_order_status('${PO_2}', 'cancel')" \
         "select receive_purchase_order('${PO_2}',
           jsonb_build_array(jsonb_build_object('po_line_id', (select id from po_lines where purchase_order_id = '${PO_2}'), 'qty', 1)), null)")
check "a delivery checked in while its order is cancelled" "$n" \
  "$(psql_run -c "select status || ', ' || (select qty_received from po_lines where purchase_order_id = o.id) || ' received'
    from purchase_orders o where id = '${PO_2}'")"

# 28. A sale of a product while a delivery of it is being checked in (0129):
#     receiving locks its products "for no key update", which a sale's
#     key-share lock on the product doesn't wait for. (With FOR UPDATE, 0126,
#     the sale waited, and a sale ringing two products in the other order could
#     deadlock with the delivery.) Session A receives and holds; the sale must
#     finish well within the hold.
PO_3=$(new_sent_order)
SESSION_28="race-a-$$-28"
( PGAPPNAME="$SESSION_28" psql "$DB_URL" -qAt -v ON_ERROR_STOP=1 \
    -c "begin; select receive_purchase_order('${PO_3}',
          jsonb_build_array(jsonb_build_object('po_line_id', (select id from po_lines where purchase_order_id = '${PO_3}'), 'qty', 1)), null);
        select pg_sleep(${HOLD_SECONDS}); commit;" >/dev/null 2>&1 ) &
if wait_until_holding "$SESSION_28" $!; then
  started=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
  sale_ok=1
  psql_run -c "select record_sale('[{\"product_id\":\"${PRODUCT}\",\"qty\":1,\"unit_price\":20}]'::jsonb, null,
    '[{\"method\":\"credit\",\"amount\":${SPEND_TOTAL}}]'::jsonb, '${RUN_TAG}')" >/dev/null || sale_ok=0
  finished=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
  wait
  waited=$(perl -e "printf '%.2f', ${finished} - ${started}")
  if [[ "$sale_ok" == "0" ]]; then
    echo "FAILED - the sale during a delivery was refused"
    failures=$((failures + 1))
  elif perl -e "exit(!(${waited} < ${HOLD_SECONDS} / 2))"; then
    echo "ok     - a sale isn't held up by a delivery of the same product (${waited}s)"
  else
    echo "FAILED - a sale waited ${waited}s for a delivery of the same product to finish"
    failures=$((failures + 1))
  fi
else
  wait
  failures=$((failures + 1))
fi

# 29–34 need no other stock count open (only one can be), so they're skipped
# on a database where someone has left one open.
OPEN_COUNT=$(psql_run -c "select coalesce((select 'SC-' || number from stock_counts where status = 'open'), '')")
if [[ -n "$OPEN_COUNT" ]]; then
  echo "skip   - stock count races: ${OPEN_COUNT} is open on this database"
else
# 29. Two registers scan the same product into a stock count at once (0131):
#     scans add to the line rather than overwrite it, so both are counted.
COUNT_1=$(psql_run -c "select start_stock_count(array['${CATEGORY}'::uuid], null, '${RUN_TAG}')")
n=$(race "select count_stock_scan('${COUNT_1}', '${RUN_TAG}-count')")
counted=$(psql_run -c "select coalesce(counted_qty, 0) from stock_count_lines
  where stock_count_id = '${COUNT_1}' and product_id = '${COUNT_PRODUCT}'")
if [[ "$n" == "2" && "$counted" == "2.000" ]]; then
  echo "ok     - the same product scanned into a count by two registers at once (counted ${counted})"
else
  echo "FAILED - the same product scanned into a count by two registers at once: ${n} of 2 scans worked, counted ${counted}"
  failures=$((failures + 1))
fi
psql_run -c "update stock_counts set status = 'cancelled', cancelled_at = now() where id = '${COUNT_1}'" >/dev/null

# 30. Two registers start a stock count at once (0131): only one count is open.
n=$(race "select start_stock_count(array['${CATEGORY}'::uuid], null, '${RUN_TAG}')")
check "two stock counts started at once" "$n" \
  "$(psql_run -c "select count(*) || ' open' from stock_counts where status = 'open'")"
psql_run -c "update stock_counts set status = 'cancelled', cancelled_at = now() where note = '${RUN_TAG}' and status = 'open'" >/dev/null

# A count of COUNT_PRODUCT with $1 counted, ready to post.
new_counted_count() {
  local count
  count=$(psql_run -c "select start_stock_count(array['${CATEGORY}'::uuid], null, '${RUN_TAG}')" | head -1)
  psql_run -c "select set_stock_count_qty('${count}', '${COUNT_PRODUCT}', $1)" >/dev/null
  echo "$count"
}

# 31. A sale of a counted product while its count is being posted (0132,
#     0133): posting doesn't lock the count's products, so the sale doesn't
#     wait, with oversell blocking off or on. The count was taken before the
#     sale, so stock ends up at what was counted less the one sold.
sale_during_post() {
  local mode="$1" count session started finished waited sale_ok on_hand
  psql_run -c "update settings set block_oversell = ${mode} where id" >/dev/null
  count=$(new_counted_count 3)
  session="race-a-$$-31-${mode}"
  ( PGAPPNAME="$session" psql "$DB_URL" -qAt -v ON_ERROR_STOP=1 \
      -c "begin; select post_stock_count('${count}', null, null); select pg_sleep(${HOLD_SECONDS}); commit;" >/dev/null 2>&1 ) &
  if wait_until_holding "$session" $!; then
    started=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
    sale_ok=1
    psql_run -c "select record_sale('[{\"product_id\":\"${COUNT_PRODUCT}\",\"qty\":1,\"unit_price\":20}]'::jsonb, null,
      '[{\"method\":\"credit\",\"amount\":${SPEND_TOTAL}}]'::jsonb, '${RUN_TAG}')" >/dev/null || sale_ok=0
    finished=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
    wait
    waited=$(perl -e "printf '%.2f', ${finished} - ${started}")
    on_hand=$(psql_run -c "select on_hand from product_stock where product_id = '${COUNT_PRODUCT}'")
    if [[ "$sale_ok" == "0" ]]; then
      echo "FAILED - the sale during a count's posting was refused (block overselling ${mode})"
      failures=$((failures + 1))
    elif ! perl -e "exit(!(${waited} < ${HOLD_SECONDS} / 2))"; then
      echo "FAILED - a sale waited ${waited}s for a count of the same product to post (block overselling ${mode})"
      failures=$((failures + 1))
    elif [[ "$on_hand" != "2.000" ]]; then
      echo "FAILED - after a sale during posting, on hand is ${on_hand}, not 2 (3 counted, 1 sold; block overselling ${mode})"
      failures=$((failures + 1))
    else
      echo "ok     - a sale isn't held up by a count being posted, and stock comes out right (block overselling ${mode}, ${waited}s, on hand ${on_hand})"
    fi
  else
    wait
    failures=$((failures + 1))
  fi
}
sale_during_post false
sale_during_post true
psql_run -c "update settings set block_oversell = false where id" >/dev/null

# 32. A scan while the count is being posted (0132): posting locks the count,
#     so the scan waits and is then refused; it can't slip in uncounted.
COUNT_3=$(new_counted_count 3)
n=$(race "select post_stock_count('${COUNT_3}', null, null)" \
         "select count_stock_scan('${COUNT_3}', '${RUN_TAG}-count')")
check "a scan into a count while it's posted" "$n" \
  "$(psql_run -c "select status || ', ' || counted_qty || ' counted' from stock_counts c
    join stock_count_lines l on l.stock_count_id = c.id and l.product_id = '${COUNT_PRODUCT}' where c.id = '${COUNT_3}'")"

# 33. The same count posted by two admins at once (0132): only one posts it,
#     so its difference (7 counted, 3 on hand) isn't adjusted twice.
COUNT_4=$(new_counted_count 7)
n=$(race "select post_stock_count('${COUNT_4}', null, null)")
check "one count posted twice at once" "$n" \
  "$(psql_run -c "select count(*) || ' adjustment(s), on hand ' || (select on_hand from product_stock
    where product_id = '${COUNT_PRODUCT}') from inventory_txns where stock_count_id = '${COUNT_4}'")"

# 34. Two registers scan a product from outside the count's area at the same
#     moment, the first scans of it (0131, 0133): one extra line is added and
#     both scans count.
COUNT_5=$(psql_run -c "select start_stock_count(array['${RACQUET_CATEGORY}'::uuid], null, '${RUN_TAG}')")
n=$(race "select count_stock_scan('${COUNT_5}', '${RUN_TAG}-count')")
lines=$(psql_run -c "select count(*) || ' line(s), counted ' || coalesce(max(counted_qty), 0) || ', in area ' || bool_or(in_area)
  from stock_count_lines where stock_count_id = '${COUNT_5}' and product_id = '${COUNT_PRODUCT}'")
if [[ "$n" == "2" && "$lines" == "1 line(s), counted 2.000, in area false" ]]; then
  echo "ok     - an out-of-area product first scanned by two registers at once (${lines})"
else
  echo "FAILED - an out-of-area product first scanned by two registers at once: ${n} of 2 scans worked (${lines})"
  failures=$((failures + 1))
fi
psql_run -c "update stock_counts set status = 'cancelled', cancelled_at = now() where id = '${COUNT_5}'" >/dev/null
fi

# 35. The same import posted by two admins at once (0143): only one posts it,
#     so its product and stock aren't brought in twice.
IMPORT=$(new_id)
psql_run <<SQL >/dev/null
  insert into import_batches (id, source) values ('${IMPORT}', '${RUN_TAG}');
  insert into import_rows (batch_id, row_no, kind, data) values
    ('${IMPORT}', 1, 'product', jsonb_build_object('category', (select name from categories where id = '${CATEGORY}'),
                                                   'name', '${RUN_TAG}-import', 'price', '5', 'qty', '4'));
SQL
n=$(race "select post_import('${IMPORT}')")
made=$(psql_run -c "select count(*) || ' product(s), on hand ' || trim_scale(coalesce(sum(s.on_hand), 0))
  from products p join product_stock s on s.product_id = p.id where p.name = '${RUN_TAG}-import'")
check "one import posted twice at once" "$n" "$made"
if [[ "$made" != "1 product(s), on hand 4" ]]; then
  echo "FAILED - one import posted twice at once: ${made}"
  failures=$((failures + 1))
fi

# 36. An import changing two products while a register holds both, one after the
#     other by id as a sale does (0149). The file lists them the other way
#     round; without its locks taken up front, the two stop each other.
IMPORT_2=$(new_id)
read -r FIRST_ID SECOND_ID <<<"$(psql_run -F ' ' -c "select least(a, b), greatest(a, b) from (select gen_random_uuid() a, gen_random_uuid() b) x")"
psql_run <<SQL >/dev/null
  insert into products (id, category_id, brand, name, sell_price) values
    ('${FIRST_ID}', '${CATEGORY}', 'First', '${RUN_TAG}-import', 5), ('${SECOND_ID}', '${CATEGORY}', 'Second', '${RUN_TAG}-import', 5);
  insert into import_batches (id, source) values ('${IMPORT_2}', '${RUN_TAG}');
  insert into import_rows (batch_id, row_no, kind, data)
  select '${IMPORT_2}', v.row_no, 'product', jsonb_build_object('category', c.name, 'brand', v.brand, 'name', '${RUN_TAG}-import', 'price', '6')
    from categories c, (values (1, 'Second'), (2, 'First')) v(row_no, brand) where c.id = '${CATEGORY}';
  select preview_import('${IMPORT_2}');
SQL
psql_run -c "begin" -c "select 1 from products where id = '${FIRST_ID}' for no key update" -c "select pg_sleep(${HOLD_SECONDS})" \
         -c "select 1 from products where id = '${SECOND_ID}' for no key update" -c "commit" >"$RACE_DIR/register" 2>&1 &
REGISTER_PID=$!
sleep 0.5
psql_run -c "select post_import('${IMPORT_2}')" >"$RACE_DIR/import" 2>&1 || true
wait "$REGISTER_PID" || true
prices=$(psql_run -c "select string_agg(trim_scale(sell_price)::text, ', ') from products where id in ('${FIRST_ID}', '${SECOND_ID}')")
if grep -qi "deadlock" "$RACE_DIR/register" "$RACE_DIR/import" || [[ "$prices" != "6, 6" ]]; then
  echo "FAILED - an import and a register changing the same two products: prices ${prices}; $(cat "$RACE_DIR/register" "$RACE_DIR/import" | grep -i error | head -2)"
  failures=$((failures + 1))
else
  echo "ok     - an import and a register changing the same two products (they queue; prices ${prices})"
fi

# 37–39 use a second store, taken away again at the end (0152–0156).
MAIN=$(psql_run -c "select current_location_id()")
psql_run -c "insert into locations (id, name) values ('${EASTSIDE}', '${RUN_TAG}')" >/dev/null
AT_MAIN="select set_config('request.headers', '{\"x-acestock-location\":\"${MAIN}\"}', true)"
AT_EASTSIDE="select set_config('request.headers', '{\"x-acestock-location\":\"${EASTSIDE}\"}', true)"
psql_run <<SQL >/dev/null
  update settings set block_oversell = true, cash_needs_drawer = false, time_zone = coalesce(time_zone, 'UTC') where id;
  insert into products (id, category_id, name, sell_price) values ('${TWO_STORES}', '${CATEGORY}', 'Two stores', 20);
  insert into inventory_txns (txn_type, product_id, qty, location_id) values
    ('receive', '${TWO_STORES}', 1, '${MAIN}'), ('receive', '${TWO_STORES}', 1, '${EASTSIDE}'),
    ('receive', '${STRING_A}', 1, '${EASTSIDE}');
  insert into customer_rackets (id, customer_id, model) values ('${RACKET_10}', '${CUSTOMER}', 'Tenth frame');
  insert into string_jobs (id, customer_racket_id, main_product_id, cross_product_id, main_tension, cross_tension, price, strung_by, location_id)
  values ('${JOB_10}', '${RACKET_10}', '${STRING_A}', '${STRING_A}', 52, 52, 20, 'Concurrency', '${MAIN}');
SQL
check_both() {
  local name="$1" successes="$2" detail="$3" expected="$4"
  if [[ "$successes" == "2" && "$detail" == "$expected" ]]; then
    echo "ok     - ${name} (${detail})"
  else
    echo "FAILED - ${name}: ${successes} of 2 worked (${detail}; expected ${expected})"
    failures=$((failures + 1))
  fi
}

# 37. The last one at each store sold at the same moment (0154): each store
#     sells its own, so both sales go through.
SELL_LAST="select record_sale('[{\"product_id\":\"${TWO_STORES}\",\"qty\":1,\"unit_price\":20}]'::jsonb, null,
  '[{\"method\":\"credit\",\"amount\":${SPEND_TOTAL}}]'::jsonb, '${RUN_TAG}')"
n=$(race "${AT_MAIN}; ${SELL_LAST}" "${AT_EASTSIDE}; ${SELL_LAST}")
check_both "the last one at each of two stores sold at once" "$n" "$(psql_run -c "select string_agg(trim_scale(on_hand)::text, ', ')
  from location_stock where product_id = '${TWO_STORES}' and location_id in ('${MAIN}', '${EASTSIDE}')")" "0, 0"

# 38. A job completed while it's being moved to another store (0155): completing
#     waits, then uses the new store's string. Both run as staff, so the move's
#     string check runs too (6D review).
n=$(race "${AS_STAFF}; ${AT_MAIN}; select move_string_job('${JOB_10}', '${EASTSIDE}')" \
         "${AS_STAFF}; ${AT_MAIN}; select advance_string_job('${JOB_10}', 'complete')")
check_both "a job completed while it moves to another store" "$n" "$(psql_run -c "select 'Eastside has ' || trim_scale(on_hand)
  from location_stock where product_id = '${STRING_A}' and location_id = '${EASTSIDE}'")" "Eastside has 0"

# 39. One store's day closed while the other rings a sale (0156): the sale waits
#     for the close, then goes through, and isn't in the closing store's report.
n=$(race "${AT_EASTSIDE}; select close_day(shop_day(now()))" \
         "${AT_MAIN}; select record_sale('[{\"product_id\":\"${PRODUCT}\",\"qty\":1,\"unit_price\":20}]'::jsonb, null,
  '[{\"method\":\"credit\",\"amount\":${SPEND_TOTAL}}]'::jsonb, '${RUN_TAG}')")
check_both "one store's day closed while another sells" "$n" "$(psql_run -c "select count(*) || ' close, '
  || case when max((report #>> '{sales,count}')::int)
               = (select count(*) from sales where location_id = '${EASTSIDE}' and shop_day(sold_at) = shop_day(now()))
          then 'only Eastside''s sales in it' else 'another store''s sale in it' end
  from day_closes where location_id = '${EASTSIDE}' and reopened_at is null")" "1 close, only Eastside's sales in it"

# 40–42: transfers between the two stores (0159).
psql_run <<SQL >/dev/null
  update settings set block_oversell = true where id;
  insert into products (id, category_id, name, sell_price) values
    ('${TRANSFER_ITEM}', '${CATEGORY}', 'Transfer last one', 20),
    ('${TRANSFER_A}', '${CATEGORY}', 'Transfer A', 20), ('${TRANSFER_B}', '${CATEGORY}', 'Transfer B', 20);
  insert into inventory_txns (txn_type, product_id, qty, location_id) values
    ('receive', '${TRANSFER_ITEM}', 1, '${MAIN}'),
    ('receive', '${TRANSFER_A}', 5, '${MAIN}'), ('receive', '${TRANSFER_A}', 5, '${EASTSIDE}'),
    ('receive', '${TRANSFER_B}', 5, '${MAIN}'), ('receive', '${TRANSFER_B}', 5, '${EASTSIDE}');
  insert into product_units (product_id, barcode, status, location_id)
  values ('${UNIT_PRODUCT}', '${RUN_TAG}-T1', 'in_stock', '${MAIN}');
SQL
# A draft prepared at a store, as staff; prints its id.
draft() {
  psql_run -c "begin; ${AS_STAFF}; $1" \
           -c "select save_stock_transfer(null, '$2', '$3'::jsonb, '$4'::jsonb, '${RUN_TAG}')" -c "commit" | tail -1
}
TRANSFER_UNIT=$(psql_run -c "select id from product_units where barcode = '${RUN_TAG}-T1'")

# 40. The last one sold while a transfer sends it, with overselling blocked:
#     one goes through, and Main never goes below zero.
LAST_ONE=$(draft "${AT_MAIN}" "${EASTSIDE}" "[{\"product_id\":\"${TRANSFER_ITEM}\",\"qty\":1}]" "[]")
n=$(race "${AS_STAFF}; ${AT_MAIN}; select send_stock_transfer('${LAST_ONE}')" \
         "${AS_STAFF}; ${AT_MAIN}; select record_sale('[{\"product_id\":\"${TRANSFER_ITEM}\",\"qty\":1,\"unit_price\":20}]'::jsonb, null,
  '[{\"method\":\"credit\",\"amount\":${SPEND_TOTAL}}]'::jsonb, '${RUN_TAG}')")
check "the last one sold while a transfer sends it (block overselling on)" "$n" "$(psql_run -c "select 'Main has '
  || trim_scale(on_hand) from location_stock where product_id = '${TRANSFER_ITEM}' and location_id = '${MAIN}'")"

# 41. One frame on two transfers sent at once: only one sends it.
FIRST=$(draft "${AT_MAIN}" "${EASTSIDE}" "[]" "[\"${TRANSFER_UNIT}\"]")
SECOND=$(draft "${AT_MAIN}" "${EASTSIDE}" "[]" "[\"${TRANSFER_UNIT}\"]")
n=$(race "${AS_STAFF}; ${AT_MAIN}; select send_stock_transfer('${FIRST}')" \
         "${AS_STAFF}; ${AT_MAIN}; select send_stock_transfer('${SECOND}')")
check "one frame sent on two transfers at once" "$n" "$(psql_run -c "select count(*) || ' sent' from stock_transfers
  where id in ('${FIRST}', '${SECOND}') and status = 'sent'")"

# 42. Main and Eastside send each other the same two products at once, listed
#     in opposite orders: products are locked in id order, so both go through.
TO_EAST=$(draft "${AT_MAIN}" "${EASTSIDE}" \
  "[{\"product_id\":\"${TRANSFER_B}\",\"qty\":1},{\"product_id\":\"${TRANSFER_A}\",\"qty\":1}]" "[]")
TO_MAIN=$(draft "${AT_EASTSIDE}" "${MAIN}" \
  "[{\"product_id\":\"${TRANSFER_A}\",\"qty\":1},{\"product_id\":\"${TRANSFER_B}\",\"qty\":1}]" "[]")
n=$(race "${AS_STAFF}; ${AT_MAIN}; select send_stock_transfer('${TO_EAST}')" \
         "${AS_STAFF}; ${AT_EASTSIDE}; select send_stock_transfer('${TO_MAIN}')")
check_both "two stores send each other the same products at once" "$n" "$(psql_run -c "select count(*) || ' sent'
  from stock_transfers where id in ('${TO_EAST}', '${TO_MAIN}') and status = 'sent'")" "2 sent"

# 43–44: receiving (0160). AS_ADMIN signs in as an admin.
AS_ADMIN="select set_config('request.jwt.claim.sub', '${ADMIN_ID}', true),
  set_config('request.jwt.claims', '{\"sub\":\"${ADMIN_ID}\",\"role\":\"authenticated\"}', true);
  set local role authenticated"
RECEIVE=$(draft "${AT_MAIN}" "${EASTSIDE}" "[{\"product_id\":\"${TRANSFER_A}\",\"qty\":2}]" "[]")
psql_run -c "begin; ${AS_STAFF}; ${AT_MAIN}" -c "select send_stock_transfer('${RECEIVE}')" -c "commit" >/dev/null

# 43. The same box checked in at two registers at once: it's received once.
n=$(race "${AS_STAFF}; ${AT_EASTSIDE}; select receive_stock_transfer('${RECEIVE}', '[{\"product_id\":\"${TRANSFER_A}\",\"qty\":2}]', '[]')" \
         "${AS_STAFF}; ${AT_EASTSIDE}; select receive_stock_transfer('${RECEIVE}', '[{\"product_id\":\"${TRANSFER_A}\",\"qty\":2}]', '[]')")
check "the same transfer received at two registers at once" "$n" "$(psql_run -c "select 'Eastside got '
  || trim_scale(sum(qty)) from inventory_txns where stock_transfer_id = '${RECEIVE}' and qty > 0")"

# 44. A transfer received while an admin finishes it as lost: one wins, and
#     every unit is counted once.
SETTLE=$(draft "${AT_MAIN}" "${EASTSIDE}" "[{\"product_id\":\"${TRANSFER_B}\",\"qty\":2}]" "[]")
psql_run -c "begin; ${AS_STAFF}; ${AT_MAIN}" -c "select send_stock_transfer('${SETTLE}')" -c "commit" >/dev/null
n=$(race "${AS_STAFF}; ${AT_EASTSIDE}; select receive_stock_transfer('${SETTLE}', '[{\"product_id\":\"${TRANSFER_B}\",\"qty\":2}]', '[]')" \
         "${AS_ADMIN}; ${AT_MAIN}; select finish_stock_transfer('${SETTLE}', '[]', '[]')")
check "a transfer received while it's finished as lost" "$n" "$(psql_run -c "select 'received '
  || trim_scale(qty_received) || ', lost ' || trim_scale(qty_lost) from stock_transfer_lines where stock_transfer_id = '${SETTLE}'")"

# 45–46: counting each store (0162). They need no open count at either store.
OPEN_COUNT=$(psql_run -c "select coalesce((select string_agg('SC-' || number, ', ') from stock_counts
  where status = 'open' and location_id in ('${MAIN}', '${EASTSIDE}')), '')")
if [[ -n "$OPEN_COUNT" ]]; then
  echo "skip   - per-store count races: ${OPEN_COUNT} is open on this database"
else
psql_run <<SQL >/dev/null
  insert into product_units (product_id, barcode, status, location_id) values
    ('${UNIT_PRODUCT}', '${RUN_TAG}-X', 'in_stock', '${EASTSIDE}'),
    ('${UNIT_PRODUCT}', '${RUN_TAG}-Y', 'in_stock', '${EASTSIDE}');
SQL
# A count of the racquet category at a store, with the given frames seen; prints its id.
frame_count() {
  local count
  count=$(psql_run -c "begin; ${AS_STAFF}; $1" \
                   -c "select start_stock_count(array['${RACQUET_CATEGORY}'::uuid], null, '${RUN_TAG}')" -c "commit" | tail -1)
  psql_run -c "begin; ${AS_STAFF}; $1" -c "select count_stock_scan('${count}', '${RUN_TAG}-' || f) from unnest(string_to_array('$2', ',')) f" \
           -c "commit" >/dev/null
  echo "$count"
}

# 45. Main and Eastside post their counts at once. Frame X is recorded at
#     Eastside, but it's at Main: Eastside's count misses it and Main's finds
#     it. Posts take turns, so X ends up in stock at Main whichever goes first.
EAST_COUNT=$(frame_count "${AT_EASTSIDE}" "Y")
MAIN_COUNT=$(frame_count "${AT_MAIN}" "X")
n=$(race "${AS_ADMIN}; ${AT_EASTSIDE}; select post_stock_count('${EAST_COUNT}', null, null)" \
         "${AS_ADMIN}; ${AT_MAIN}; select post_stock_count('${MAIN_COUNT}', null, null)")
check_both "two stores post counts at once, one missing a frame the other found" "$n" "$(psql_run -c "select 'X '
  || status || case when location_id = '${MAIN}' then ' at Main' else ' at Eastside' end
  from product_units where barcode = '${RUN_TAG}-X'")" "X in_stock at Main"

# 46. A transfer received at Eastside while Eastside's count is posted. Frame Z
#     comes in after the count began, so it's "new" to the count (or not yet
#     there): the post leaves it in stock either way.
psql_run -c "insert into product_units (product_id, barcode, status, location_id)
  values ('${UNIT_PRODUCT}', '${RUN_TAG}-Z', 'in_stock', '${MAIN}')" >/dev/null
ARRIVING=$(draft "${AT_MAIN}" "${EASTSIDE}" "[]" "[\"$(psql_run -c "select id from product_units where barcode = '${RUN_TAG}-Z'")\"]")
psql_run -c "begin; ${AS_STAFF}; ${AT_MAIN}" -c "select send_stock_transfer('${ARRIVING}')" -c "commit" >/dev/null
EAST_COUNT=$(frame_count "${AT_EASTSIDE}" "Y")
n=$(race "${AS_ADMIN}; ${AT_EASTSIDE}; select post_stock_count('${EAST_COUNT}', null, null)" \
         "${AS_STAFF}; ${AT_EASTSIDE}; select receive_stock_transfer('${ARRIVING}', '[]',
  (select jsonb_agg(product_unit_id) from stock_transfer_units where stock_transfer_id = '${ARRIVING}'))")
check_both "a transfer received while its store's count is posted" "$n" "$(psql_run -c "select 'Z '
  || status || case when location_id = '${EASTSIDE}' then ' at Eastside' else ' at Main' end
  from product_units where barcode = '${RUN_TAG}-Z'")" "Z in_stock at Eastside"
fi

# 47–48: closing a store (0165) while stock comes into it. Each race has its
#     own new, empty store; whichever goes first, the store never ends up
#     closed with stock in it.
new_store() {
  psql_run -c "begin; ${AS_ADMIN}" -c "insert into locations (name) values ('${RUN_TAG} $1') returning id" -c "commit" \
    | grep -E '^[0-9a-f-]{36}$'
}
store_state() {
  psql_run -c "select case when is_active then 'open' else 'closed' end || ' with '
    || coalesce((select trim_scale(sum(qty)) from inventory_txns where location_id = '$1'), 0) || ' in stock'
    from locations where id = '$1'"
}

# 47. Stock is received at a store while an admin closes it: the close waits,
#     sees the stock and is refused.
CLOSING=$(new_store "closing 1")
AT_CLOSING="select set_config('request.headers', '{\"x-acestock-location\":\"${CLOSING}\"}', true)"
n=$(race "${AS_STAFF}; ${AT_CLOSING}; select receive_stock('${ADJUST_PRODUCT}', 1, null, null, '${RUN_TAG}')" \
         "${AS_ADMIN}; ${AT_MAIN}; select set_location_active('${CLOSING}', false)")
check "a store closed while stock comes in" "$n" "$(store_state "${CLOSING}")"
# Empty it and close it, so later runs see only Main and Eastside.
psql_run -c "begin; ${AS_ADMIN}; ${AT_CLOSING}" -c "select adjust_stock('${ADJUST_PRODUCT}', -1, 'count')" \
         -c "select set_location_active('${CLOSING}', false)" -c "commit" >/dev/null

# 48. An admin closes a store while stock is received there: the receipt waits,
#     finds the store closed and is refused.
CLOSING=$(new_store "closing 2")
AT_CLOSING="select set_config('request.headers', '{\"x-acestock-location\":\"${CLOSING}\"}', true)"
n=$(race "${AS_ADMIN}; ${AT_MAIN}; select set_location_active('${CLOSING}', false)" \
         "${AS_STAFF}; ${AT_CLOSING}; select receive_stock('${ADJUST_PRODUCT}', 1, null, null, '${RUN_TAG}')")
check "stock comes in while its store closes" "$n" "$(store_state "${CLOSING}")"

# 49. The same ticket sent twice at once (a retry while the first request is
#     still running): both are answered, with one sale saved (0167).
REPEATED=$(new_id)
n=$(race "${AS_STAFF}; ${AT_MAIN}; select record_sale('[{\"product_id\":\"${PRODUCT}\",\"qty\":1,\"unit_price\":20}]'::jsonb, null,
  '[{\"method\":\"credit\",\"amount\":${SPEND_TOTAL}}]'::jsonb, '${RUN_TAG}', null, null, '${REPEATED}')")
check_both "the same ticket sent twice at once" "$n" "$(psql_run -c "select count(*) || ' sale, '
  || (select count(*) from sale_lines where sale_id = '${REPEATED}') || ' line' from sales where id = '${REPEATED}'")" "1 sale, 1 line"

# 50. The same stock change sent twice at once (a browser repeating it by
#     itself): both are answered, and the stock moves once (0169).
REPEATED=$(new_id)
n=$(race "${AS_STAFF}; ${AT_MAIN}; select run_once('${REPEATED}', 'receive_stock',
  '{\"p_product_id\":\"${ADJUST_PRODUCT}\",\"p_qty\":2,\"p_unit_cost\":null,\"p_location\":null,\"p_note\":\"${REPEATED}\"}')")
check_both "the same stock received twice at once" "$n" "$(psql_run -c "select count(*) || ' receipt of ' || trim_scale(sum(qty))
  from inventory_txns where note = '${REPEATED}'")" "1 receipt of 2"

rm -rf "$RACE_DIR"
if (( failures > 0 )); then
  echo "${failures} concurrency check(s) failed"
  exit 1
fi
echo "All concurrency checks passed"
