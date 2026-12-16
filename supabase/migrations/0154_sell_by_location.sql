-- =============================================================================
-- 0154_sell_by_location.sql — registers sell from their own store's stock
-- (AceStock, Phase 6D)
--
-- Restates, changing only what's named:
--   sale_totals, string_change_quote, change_paid_string_job — the store's
--     own sales tax rate, if it has one.
--   record_sale, quote_sale — stock is checked at the register's store, and a
--     racquet frame recorded at another store is refused, naming that store.
--   record_refund — a returned frame is now in the store that took it back.
--     (Returned stock already is: its entry takes the register's store, 0153.)
--   adjust_stock — the "can't go below zero" check is the store's own stock.
--   hold_ticket, recall_held_ticket — a held ticket belongs to the store that
--     held it, and is recalled there.
-- Products are still locked whole, so the same product sold at two stores at
-- once waits a moment; that's the lock every other stock change takes too.
--
-- Re-runnable.
-- =============================================================================

CREATE OR REPLACE FUNCTION public.sale_totals(p_lines jsonb, p_ticket jsonb DEFAULT NULL::jsonb, p_tax_exempt boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_rate        numeric;
  v_tax_string  boolean;
  v_cap         numeric;
  v_line        jsonb;
  v_qty         integer;
  v_price       numeric;
  v_line_each   numeric;
  v_ticket_each numeric;
  v_unit        numeric;
  v_line_total  numeric;
  v_taxed       boolean;
  v_list        numeric;
  v_changed     boolean;
  v_eligible    boolean;
  v_base        numeric;
  v_percent     numeric;
  v_ticket      numeric := nullif(nullif(p_ticket->>'discount', '')::numeric, 0);
  v_ticket_dollars boolean := false;
  v_after_line  numeric := 0;
  v_lines       jsonb := '[]'::jsonb;
  v_subtotal    numeric := 0;
  v_taxable     numeric := 0;
  v_discounts   numeric := 0;
  v_max_percent numeric := 0;
  v_tax         numeric;
  -- Group pricing (0138): the ticket's customer, as the caller passed it.
  v_customer    uuid := nullif(p_ticket->>'customer_id', '')::uuid;
  v_group       jsonb;
  v_group_each  numeric;
begin
  select tax_stringing, staff_discount_cap into v_tax_string, v_cap from settings where id = true;
  v_rate := location_tax_rate(current_location_id());
  -- A tax-exempt customer pays no tax on anything.
  v_rate       := case when coalesce(p_tax_exempt, false) then 0 else coalesce(v_rate, 0) end;
  v_tax_string := coalesce(v_tax_string, false);

  -- What the eligible items cost after their line discounts: the base a
  -- dollar ticket discount is spread over.
  for v_line in select value from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb))
  loop
    v_group := group_line_price(v_line, v_customer);
    if nullif(v_line->>'gift_card_id', '') is null then
      v_price := (v_line->>'unit_price')::numeric;
      v_after_line := v_after_line
        + (v_line->>'qty')::integer * (v_price - coalesce((v_group->>'each')::numeric,
                                                          discount_each(v_price, nullif(v_line->>'discount', '')::numeric)));
    elsif coalesce(nullif(v_line->>'discount', '')::numeric, 0) <> 0 then
      raise exception 'A gift card sale can''t be discounted';
    end if;
  end loop;

  if v_ticket is not null and v_ticket > 1 then
    if v_ticket <> round(v_ticket, 2) then
      raise exception 'A dollar discount must be in whole cents';
    end if;
    if v_ticket > v_after_line then
      raise exception 'A $% ticket discount is more than the $% of items it applies to',
        to_char(v_ticket, 'FM999999990.00'), to_char(v_after_line, 'FM999999990.00');
    end if;
    v_ticket_dollars := true;
  elsif v_ticket is not null and v_ticket < 0 then
    raise exception 'A discount can''t be negative';
  end if;

  for v_line in select value from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) with ordinality order by ordinality
  loop
    v_qty      := (v_line->>'qty')::integer;
    v_price    := (v_line->>'unit_price')::numeric;
    v_eligible := nullif(v_line->>'gift_card_id', '') is null;
    v_line_each   := 0;
    v_ticket_each := 0;
    v_group       := group_line_price(v_line, v_customer);
    v_group_each  := coalesce((v_group->>'each')::numeric, 0);
    if v_eligible then
      v_line_each := coalesce((v_group->>'each')::numeric, discount_each(v_price, nullif(v_line->>'discount', '')::numeric));
      v_ticket_each := case
        when v_ticket is null then 0
        -- Multiply before dividing, so an exact half cent rounds up as it should.
        when v_ticket_dollars then round((v_price - v_line_each) * v_ticket / v_after_line, 2)
        else discount_each(v_price - v_line_each, v_ticket)
      end;
    end if;
    v_unit       := v_price - v_line_each - v_ticket_each;
    v_line_total := v_qty * v_unit;
    v_taxed := case
      when nullif(v_line->>'product_id', '') is not null then true
      when nullif(v_line->>'string_job_id', '') is not null then v_tax_string
      else false
    end;
    v_list := case
      when nullif(v_line->>'product_id', '') is not null then
        (select sell_price from products where id = nullif(v_line->>'product_id', '')::uuid)
      when nullif(v_line->>'string_job_id', '') is not null then
        (select price from string_jobs where id = nullif(v_line->>'string_job_id', '')::uuid)
    end;
    v_changed := v_list is not null and v_price <> v_list;
    v_base    := coalesce(v_list, v_price);
    -- The staff limit counts what staff took off the catalog price: the
    -- group's own discount is added back before measuring (0139), all of it,
    -- even when the typed price is less than the group takes off (0151).
    v_percent := case when v_base > 0
                      then greatest(0, round((v_base - (v_unit + coalesce((v_group->>'full_each')::numeric, 0))) / v_base * 100, 2))
                      else 0 end;
    v_lines := v_lines || jsonb_build_array(jsonb_build_object(
      'line_total',            v_line_total,
      'taxable',               v_taxed,
      'list_price',            v_list,
      'price_changed',         v_changed,
      'price_reason',          case when v_changed then nullif(trim(v_line->>'price_reason'), '') end,
      'price_before_discount', v_price,
      'line_discount_each',    v_line_each,
      'ticket_discount_each',  v_ticket_each,
      'unit_price',            v_unit,
      'discount_reason',       case
                                 when v_group is not null then v_group->>'reason'
                                 when v_line_each > 0 then nullif(trim(v_line->>'discount_reason'), '')
                               end,
      'discount_percent',      v_percent,
      'line_discount',         case when v_group is not null then (v_group->>'entered')::numeric
                                    else nullif(nullif(v_line->>'discount', '')::numeric, 0) end,
      'customer_group_id',     v_group->>'group_id',
      'group_discount_each',   v_group_each));
    v_subtotal    := v_subtotal + v_line_total;
    v_discounts   := v_discounts + v_qty * (v_line_each + v_ticket_each);
    v_max_percent := greatest(v_max_percent, v_percent);
    if v_taxed then v_taxable := v_taxable + v_line_total; end if;
  end loop;

  v_tax := round(v_taxable * v_rate / 100.0, 2);
  return jsonb_build_object(
    'lines',                  v_lines,
    'subtotal',               v_subtotal,
    'taxable',                v_taxable,
    'tax_rate',               v_rate,
    'tax',                    v_tax,
    'total',                  v_subtotal + v_tax,
    'discount_total',         v_discounts,
    'ticket_discount_reason', case when v_ticket is not null then nullif(trim(p_ticket->>'discount_reason'), '') end,
    'max_discount_percent',   v_max_percent,
    'staff_discount_cap',     coalesce(v_cap, 100),
    'tax_exempt',             coalesce(p_tax_exempt, false)
  );
end;
$function$;

CREATE OR REPLACE FUNCTION public.string_change_quote(p_job_id uuid, p_main_product_id uuid, p_cross_product_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_job        string_jobs%rowtype;
  v_customer   uuid;
  v_old        numeric;
  v_new        numeric;
  v_diff       numeric;
  v_rate       numeric;
  v_tax_string boolean;
  v_tax        numeric;
  v_left       numeric;
  v_portion    numeric;
  v_portion_tx numeric;
  v_sale       record;
  v_allocs     jsonb := '[]'::jsonb;
  v_given      numeric := 0;
  v_given_tax  numeric := 0;
  v_refundable jsonb := '{}'::jsonb;
begin
  perform require_staff();

  select * into v_job from string_jobs where id = p_job_id;
  if not found then
    raise exception 'Unknown string job %', p_job_id;
  end if;
  if v_job.paid_sale_id is null or v_job.status <> 'entered' then
    raise exception 'Only a paid job that hasn''t been strung yet can change strings this way';
  end if;
  if p_main_product_id is null or p_cross_product_id is null then
    raise exception 'Choose the mains and crosses strings from the catalog';
  end if;

  -- Store credit goes to whoever paid for the job, else the racquet's owner.
  select coalesce(s.customer_id, r.customer_id) into v_customer
    from string_jobs j
    join customer_rackets r on r.id = j.customer_racket_id
    left join sales s on s.id = j.paid_sale_id
   where j.id = p_job_id;

  v_old  := coalesce(v_job.strings_price, string_job_strings_price(v_job.main_product_id, v_job.cross_product_id));
  v_new  := string_job_strings_price(p_main_product_id, p_cross_product_id);
  v_diff := v_new - v_old;

  if v_diff = 0 then
    return jsonb_build_object('direction', 'none', 'amount', 0, 'tax', 0, 'total', 0,
                              'old_price', v_old, 'new_price', v_new, 'customer_id', v_customer);
  end if;

  if v_diff > 0 then
    select coalesce(location_tax_rate(current_location_id()), 0), coalesce(tax_stringing, false) into v_rate, v_tax_string from settings where id;
    v_tax := case when v_tax_string then round(v_diff * v_rate / 100.0, 2) else 0 end;
    return jsonb_build_object('direction', 'charge', 'amount', v_diff, 'tax', v_tax, 'total', v_diff + v_tax,
                              'old_price', v_old, 'new_price', v_new, 'customer_id', v_customer);
  end if;

  -- Give back -v_diff from the sales that paid for the job, newest first, never
  -- more than a sale took for this job (net of earlier give-backs).
  v_left := -v_diff;
  for v_sale in
    select sl.sale_id,
           (array_agg(sl.id order by sl.created_at desc))[1] as sale_line_id,
           bool_or(sl.taxable) as taxable,
           sum(sl.qty * sl.unit_price)
             - coalesce((select sum(rl.qty * rl.unit_price) from refund_lines rl
                          where rl.kind = 'string_change'
                            and rl.sale_line_id in (select x.id from sale_lines x
                                                     where x.sale_id = sl.sale_id and x.string_job_id = p_job_id)), 0)
             as job_net
      from sale_lines sl
      join sales s on s.id = sl.sale_id
     where sl.string_job_id = p_job_id
     group by sl.sale_id, s.sold_at
     order by s.sold_at desc
  loop
    exit when v_left <= 0;
    v_portion := least(v_left, greatest(v_sale.job_net, 0));
    continue when v_portion <= 0;
    v_portion_tx := sale_refund_tax(v_sale.sale_id, case when v_sale.taxable then v_portion else 0 end, null);
    v_allocs := v_allocs || jsonb_build_object('sale_id', v_sale.sale_id, 'sale_line_id', v_sale.sale_line_id,
                                               'amount', v_portion, 'tax', v_portion_tx);
    v_given := v_given + v_portion;
    v_given_tax := v_given_tax + v_portion_tx;
    v_left := v_left - v_portion;

    -- What each payment type can give back, summed over the sales used.
    select v_refundable || coalesce(jsonb_object_agg(b.method, coalesce((v_refundable->>b.method)::numeric, 0) + b.refundable), '{}'::jsonb)
      into v_refundable
      from sale_refundable_by_method(v_sale.sale_id, null) b;
  end loop;

  return jsonb_build_object('direction', 'give_back', 'amount', v_given, 'tax', v_given_tax,
                            'total', v_given + v_given_tax, 'old_price', v_old, 'new_price', v_new,
                            'customer_id', v_customer, 'refundable', v_refundable, 'allocations', v_allocs);
end;
$function$;

CREATE OR REPLACE FUNCTION public.change_paid_string_job(p_job_id uuid, p_main_product_id uuid, p_cross_product_id uuid, p_main_tension numeric, p_cross_tension numeric, p_payments jsonb, p_reason text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_quote      jsonb;
  v_direction  text;
  v_amount     numeric;
  v_tax        numeric;
  v_total      numeric;
  v_customer   uuid;
  v_pay        jsonb;
  v_methods    text[] := '{}';
  v_amounts    numeric[] := '{}';
  v_paid       numeric := 0;
  v_i          integer;
  v_sale_id    uuid;
  v_rate       numeric;
  v_taxable    boolean;
  v_count      integer;
  v_balance    numeric;
  v_alloc      jsonb;
  v_refund_id  uuid;
  v_refund_ids uuid[] := '{}';
  v_sale_cust  uuid;
  v_need       numeric;
  v_take       numeric;
  v_changed    text[];
begin
  perform require_cents_each(p_payments, 'amount', 'Payment amount');
  perform require_staff();

  -- Lock the job, then the sales that paid for it (refunds of a sale run one
  -- at a time), so the quote below can't be raced.
  perform 1 from string_jobs where id = p_job_id for update;
  if not found then
    raise exception 'Unknown string job %', p_job_id;
  end if;
  perform 1 from sales
   where id in (select sale_id from sale_lines where string_job_id = p_job_id)
   order by id for update;

  v_quote     := string_change_quote(p_job_id, p_main_product_id, p_cross_product_id);
  v_direction := v_quote->>'direction';
  v_amount    := (v_quote->>'amount')::numeric;
  v_tax       := (v_quote->>'tax')::numeric;
  v_total     := (v_quote->>'total')::numeric;
  v_customer  := (v_quote->>'customer_id')::uuid;

  -- Payments: cash, credit and/or store credit, adding up to the total.
  for v_pay in select * from jsonb_array_elements(coalesce(p_payments, '[]'::jsonb))
  loop
    if (v_pay->>'amount')::numeric is null or (v_pay->>'amount')::numeric <= 0 then
      raise exception 'Payment amount must be positive';
    end if;
    if (v_pay->>'method') is null or (v_pay->>'method') not in ('cash', 'credit', 'store_credit') then
      raise exception 'A string change is paid or given back as cash, credit or store credit';
    end if;
    v_methods := v_methods || (v_pay->>'method');
    v_amounts := v_amounts || (v_pay->>'amount')::numeric;
    v_paid := v_paid + (v_pay->>'amount')::numeric;
  end loop;
  if abs(v_paid - v_total) > 0.005 then
    raise exception 'Payments (%) must equal the string change total (%)', v_paid, v_total;
  end if;
  if 'store_credit' = any (v_methods) and v_customer is null then
    raise exception 'Store credit needs a customer';
  end if;

  -- Change the strings. The entry rules apply (catalog strings, tensions,
  -- availability); the flag lets this paid job's price move by the difference.
  perform set_config('acestock.string_change_job', p_job_id::text, true);
  update string_jobs
     set main_product_id  = p_main_product_id,
         cross_product_id = p_cross_product_id,
         main_tension     = p_main_tension,
         cross_tension    = p_cross_tension,
         price = coalesce(price, 0) + case v_direction when 'charge' then v_amount
                                                       when 'give_back' then -v_amount
                                                       else 0 end
   where id = p_job_id;
  perform set_config('acestock.string_change_job', '', true);

  if v_direction = 'charge' then
    if 'store_credit' = any (v_methods) then
      perform 1 from customers where id = v_customer for update;
      select coalesce(sum(amount), 0) into v_balance from store_credit_txns where customer_id = v_customer;
      if v_balance < (select coalesce(sum(a), 0) from unnest(v_amounts, v_methods) as u(a, m) where m = 'store_credit') then
        raise exception 'Store credit balance % is less than the store credit used', v_balance;
      end if;
    end if;

    select coalesce(location_tax_rate(current_location_id()), 0), coalesce(tax_stringing, false) into v_rate, v_taxable from settings where id;
    v_sale_id := gen_random_uuid();
    insert into sales (id, customer_id, subtotal, tax, tax_rate, note)
    values (v_sale_id, v_customer, v_amount, v_tax, v_rate, 'String change');
    insert into sale_lines (sale_id, string_job_id, qty, unit_price, kind, taxable)
    values (v_sale_id, p_job_id, 1, v_amount, 'string_change', v_taxable);

    for v_i in 1 .. coalesce(array_length(v_methods, 1), 0)
    loop
      insert into sale_payments (sale_id, method, amount) values (v_sale_id, v_methods[v_i], v_amounts[v_i]);
      if v_methods[v_i] = 'store_credit' then
        insert into store_credit_txns (customer_id, amount, reason, sale_id)
        values (v_customer, -v_amounts[v_i], 'redeem', v_sale_id);
      end if;
    end loop;

    select count(*) into v_count from sale_payments where sale_id = v_sale_id;
    update sales
       set payment_method = case when v_count = 1
                                 then (select method from sale_payments where sale_id = v_sale_id limit 1)
                                 else 'split' end
     where id = v_sale_id;

    return jsonb_build_object('direction', 'charge', 'amount', v_amount, 'tax', v_tax, 'total', v_total,
                              'sale_id', v_sale_id);
  end if;

  if v_direction = 'give_back' then
    -- One refund per paying sale (newest first); the payments are spread over
    -- them in the order given.
    v_i := 1;
    for v_alloc in select * from jsonb_array_elements(v_quote->'allocations')
    loop
      v_refund_id := gen_random_uuid();
      select customer_id into v_sale_cust from sales where id = (v_alloc->>'sale_id')::uuid;
      insert into refunds (id, sale_id, subtotal, tax, reason)
      values (v_refund_id, (v_alloc->>'sale_id')::uuid, (v_alloc->>'amount')::numeric, (v_alloc->>'tax')::numeric,
              'String change');
      insert into refund_lines (refund_id, sale_line_id, qty, unit_price, kind)
      values (v_refund_id, (v_alloc->>'sale_line_id')::uuid, 1, (v_alloc->>'amount')::numeric, 'string_change');

      v_need := (v_alloc->>'amount')::numeric + (v_alloc->>'tax')::numeric;
      while v_need > 0.005 and v_i <= array_length(v_methods, 1)
      loop
        v_take := least(v_need, v_amounts[v_i]);
        insert into refund_payments (refund_id, method, amount) values (v_refund_id, v_methods[v_i], v_take);
        if v_methods[v_i] = 'store_credit' then
          insert into store_credit_txns (customer_id, amount, reason, sale_id)
          values (coalesce(v_sale_cust, v_customer), v_take, 'refund', (v_alloc->>'sale_id')::uuid);
        end if;
        v_need := v_need - v_take;
        v_amounts[v_i] := v_amounts[v_i] - v_take;
        if v_amounts[v_i] <= 0.005 then
          v_i := v_i + 1;
        end if;
      end loop;

      v_changed := refund_method_overages((v_alloc->>'sale_id')::uuid, v_refund_id);
      if cardinality(v_changed) > 0 then
        update refunds
           set method_changed_to = v_changed,
               method_change_reason = nullif(trim(p_reason), '')
         where id = v_refund_id;
      end if;
      v_refund_ids := v_refund_ids || v_refund_id;
    end loop;

    return jsonb_build_object('direction', 'give_back', 'amount', v_amount, 'tax', v_tax, 'total', v_total,
                              'refund_ids', to_jsonb(v_refund_ids));
  end if;

  return jsonb_build_object('direction', 'none', 'amount', 0, 'tax', 0, 'total', 0);
end;
$function$;

CREATE OR REPLACE FUNCTION public.record_sale(p_lines jsonb, p_customer_id uuid, p_payments jsonb, p_note text, p_ticket jsonb DEFAULT NULL::jsonb, p_approval_id uuid DEFAULT NULL::uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_sale_id     uuid := gen_random_uuid();
  v_line        jsonb;
  v_pay         jsonb;
  v_product     uuid;
  v_unit        uuid;
  v_serialized  boolean;
  v_job         uuid;
  v_job_status  text;
  v_job_paid    uuid;
  v_gc          uuid;
  v_qty         integer;
  v_price       numeric;
  v_line_total  numeric;
  v_index       integer;
  v_totals      jsonb;
  v_taxed       boolean;
  v_priced      jsonb;
  v_list        numeric;
  v_reason      text;
  v_subtotal    numeric;
  v_total       numeric;
  v_paid        numeric := 0;
  v_method      text;
  v_amount      numeric;
  v_bal         numeric;
  v_prev        numeric;
  v_onhand      numeric;
  v_count       integer;
  v_rate        numeric;
  v_block       boolean := false;
  v_checks      boolean := false;
  v_check_no    text;
  v_tax         numeric;
  v_unit_status text;
  v_unit_prod   uuid;
  v_unit_price  numeric;
  v_line_each   numeric;
  v_ticket_each numeric;
  v_line_disc   numeric;
  v_disc_reason text;
  v_group_id    uuid;
  v_ticket      numeric := nullif(nullif(p_ticket->>'discount', '')::numeric, 0);
  v_problem     text;
  v_approved_by uuid;
  v_exempt_id   text;
  v_credit      numeric;
  v_location    uuid := current_location_id();
  v_unit_at     uuid;
begin
  perform require_cents_each(p_lines, 'unit_price', 'Price');
  perform require_cents_each(p_payments, 'amount', 'Payment amount');
  if p_lines is null or jsonb_array_length(p_lines) = 0 then
    raise exception 'A sale needs at least one line';
  end if;
  if p_customer_id is not null
     and not exists (select 1 from customers where id = p_customer_id) then
    raise exception 'Unknown customer_id %', p_customer_id;
  end if;

  select block_oversell, accept_checks into v_block, v_checks from settings where id = true;

  -- Lock everything whose balance or state this sale checks, in a fixed order,
  -- so a concurrent sale waits here and then sees this sale's effects.
  if v_block then
    perform 1 from products
     where id in (select nullif(l->>'product_id', '')::uuid from jsonb_array_elements(p_lines) l)
     order by id for no key update;
  end if;
  perform 1 from product_units
   where id in (select nullif(l->>'product_unit_id', '')::uuid from jsonb_array_elements(p_lines) l)
   order by id for update;
  perform 1 from string_jobs
   where id in (select nullif(l->>'string_job_id', '')::uuid from jsonb_array_elements(p_lines) l)
   order by id for update;
  perform 1 from gift_cards
   where id in (
     select nullif(l->>'gift_card_id', '')::uuid from jsonb_array_elements(p_lines) l
     union
     select nullif(p->>'gift_card_id', '')::uuid from jsonb_array_elements(coalesce(p_payments, '[]'::jsonb)) p)
   order by id for update;
  if p_customer_id is not null and exists (
       select 1 from jsonb_array_elements(coalesce(p_payments, '[]'::jsonb)) p
       where p->>'method' = 'store_credit') then
    perform 1 from customers where id = p_customer_id for update;
  end if;
  if p_approval_id is not null then
    perform 1 from discount_approvals where id = p_approval_id for update;
  end if;
  -- Read after the locks above, like everything else this sale checks.
  v_exempt_id := customer_tax_exempt_id(p_customer_id);

  -- The totals, and which lines are taxed, come from sale_totals: the same
  -- function quote_sale uses, so the total the register showed before payment
  -- is the total this sale requires.
  v_totals   := sale_totals(p_lines, sale_ticket_with_customer(p_ticket, p_customer_id), v_exempt_id is not null);
  v_subtotal := (v_totals->>'subtotal')::numeric;
  v_tax      := (v_totals->>'tax')::numeric;
  v_rate     := (v_totals->>'tax_rate')::numeric;
  v_total    := (v_totals->>'total')::numeric;

  insert into sales (id, customer_id, subtotal, note, ticket_discount, ticket_discount_reason, tax_exempt_id)
  values (v_sale_id, p_customer_id, 0, nullif(trim(p_note), ''),
          v_ticket, v_totals->>'ticket_discount_reason', v_exempt_id);

  for v_line, v_index in select value, ordinality - 1 from jsonb_array_elements(p_lines) with ordinality
  loop
    v_product := nullif(v_line->>'product_id', '')::uuid;
    v_unit    := nullif(v_line->>'product_unit_id', '')::uuid;
    v_job     := nullif(v_line->>'string_job_id', '')::uuid;
    v_gc      := nullif(v_line->>'gift_card_id', '')::uuid;
    v_qty     := (v_line->>'qty')::integer;
    v_price   := (v_line->>'unit_price')::numeric;
    v_priced  := v_totals->'lines'->v_index;
    v_taxed   := (v_priced->>'taxable')::boolean;
    v_list    := (v_priced->>'list_price')::numeric;
    v_reason  := v_priced->>'price_reason';
    -- The register sends the list price it showed (0105). If the catalog
    -- price has moved since, a different price would be saved as a price
    -- change nobody made: refuse, so the register shows the new price.
    if (v_line->>'list_price') is not null
       and (v_line->>'list_price')::numeric is distinct from v_list then
      raise exception 'A price changed in the catalog while this ticket was open: check the ticket and take payment again'
        using errcode = 'P0001', hint = 'price_moved';
    end if;
    v_unit_price  := (v_priced->>'unit_price')::numeric;
    v_line_each   := nullif((v_priced->>'line_discount_each')::numeric, 0);
    v_ticket_each := nullif((v_priced->>'ticket_discount_each')::numeric, 0);
    v_line_disc   := nullif(nullif(v_priced->>'line_discount', '')::numeric, 0);
    v_disc_reason := v_priced->>'discount_reason';
    v_group_id    := nullif(v_priced->>'customer_group_id', '')::uuid;

    perform require_sale_line(v_line);

    v_line_total := v_qty * v_unit_price;

    if v_product is not null then
      select is_serialized into v_serialized from products where id = v_product;
      if v_serialized is null then
        raise exception 'Unknown product_id % in sale line', v_product;
      end if;

      if v_serialized then
        -- Serialized: sell one specific physical unit; no stock ledger txn.
        if v_unit is null then
          raise exception 'Product % is serialized; a product_unit_id is required', v_product;
        end if;
        if v_qty <> 1 then
          raise exception 'Serialized items sell one unit per line (qty must be 1)';
        end if;
        select status, product_id, location_id into v_unit_status, v_unit_prod, v_unit_at
          from product_units where id = v_unit;
        if v_unit_status is null then raise exception 'Unknown product_unit_id %', v_unit; end if;
        if v_unit_prod <> v_product then raise exception 'Unit % does not belong to product %', v_unit, v_product; end if;
        if v_unit_status <> 'in_stock' then raise exception 'Unit % is not in stock (status %)', v_unit, v_unit_status; end if;
        if v_unit_at <> v_location then
          raise exception 'This frame is recorded at %: transfer it here before selling it',
            (select name from locations where id = v_unit_at);
        end if;

        insert into sale_lines (sale_id, product_id, product_unit_id, qty, unit_price, taxable, list_price, price_reason,
                              price_before_discount, line_discount, line_discount_each, ticket_discount_each, discount_reason,
                              customer_group_id)
        values (v_sale_id, v_product, v_unit, v_qty, v_unit_price, v_taxed, v_list, v_reason,
              case when v_unit_price <> v_price then v_price end, v_line_disc, v_line_each, v_ticket_each, v_disc_reason,
              v_group_id);
        update product_units
           set status = 'sold', sale_id = v_sale_id, customer_id = p_customer_id, updated_at = now()
         where id = v_unit;
      else
        -- Fungible: quantity ledger, optional oversell block.
        if v_block then
          select coalesce(sum(qty), 0) into v_onhand from inventory_txns
           where product_id = v_product and location_id = v_location;
          if v_onhand < v_qty then
            raise exception 'Not enough stock for product % (% on hand, % requested)', v_product, v_onhand, v_qty;
          end if;
        end if;
        insert into sale_lines (sale_id, product_id, qty, unit_price, taxable, list_price, price_reason,
                              price_before_discount, line_discount, line_discount_each, ticket_discount_each, discount_reason,
                              customer_group_id)
        values (v_sale_id, v_product, v_qty, v_unit_price, v_taxed, v_list, v_reason,
              case when v_unit_price <> v_price then v_price end, v_line_disc, v_line_each, v_ticket_each, v_disc_reason,
              v_group_id);
        insert into inventory_txns (txn_type, product_id, qty, sale_id) values ('sell', v_product, -v_qty, v_sale_id);
      end if;

    elsif v_job is not null then
      if v_qty <> 1 then
        raise exception 'A string job is charged once per line (qty must be 1)';
      end if;
      select status, paid_sale_id into v_job_status, v_job_paid from string_jobs where id = v_job;
      if not found then
        raise exception 'Unknown string_job_id % in sale line', v_job;
      end if;
      if v_job_status = 'cancelled' then
        raise exception 'String job % was cancelled and can''t be charged', v_job;
      end if;
      if v_job_paid = v_sale_id then
        raise exception 'String job % is on this ticket more than once', v_job;
      end if;
      if v_job_paid is not null then
        raise exception 'String job % is already paid (sale %)', v_job, v_job_paid;
      end if;
      insert into sale_lines (sale_id, string_job_id, qty, unit_price, taxable, list_price, price_reason,
                              price_before_discount, line_discount, line_discount_each, ticket_discount_each, discount_reason,
                              customer_group_id)
      values (v_sale_id, v_job, v_qty, v_unit_price, v_taxed, v_list, v_reason,
              case when v_unit_price <> v_price then v_price end, v_line_disc, v_line_each, v_ticket_each, v_disc_reason,
              v_group_id);
      -- The job's price becomes what was actually charged (a register discount
      -- sticks); the line keeps the job's price before the sale as its list price.
      update string_jobs set paid_sale_id = v_sale_id, price = v_unit_price where id = v_job;

    else
      if not exists (select 1 from gift_cards where id = v_gc) then
        raise exception 'Unknown gift_card_id % in sale line', v_gc;
      end if;
      select coalesce(sum(amount), 0) into v_prev from gift_card_txns where gift_card_id = v_gc;
      insert into sale_lines (sale_id, gift_card_id, qty, unit_price, taxable) values (v_sale_id, v_gc, v_qty, v_price, v_taxed);
      insert into gift_card_txns (gift_card_id, amount, reason, sale_id) values (v_gc, v_line_total, 'load', v_sale_id);
      if v_prev <= 0 then update gift_cards set customer_id = p_customer_id where id = v_gc; end if;
    end if;
  end loop;

  -- Discounts, checked after each line's own rules: anything over the staff
  -- limit needs an admin (signed in, or their approval, used up by this sale).
  v_problem := discount_approval_problem(v_totals, p_approval_id);
  if v_problem is not null then
    raise exception '%', v_problem;
  end if;
  if (v_totals->>'max_discount_percent')::numeric > (v_totals->>'staff_discount_cap')::numeric then
    if is_admin() then
      v_approved_by := auth.uid();
    else
      select approved_by into v_approved_by from discount_approvals where id = p_approval_id;
      update discount_approvals set sale_id = v_sale_id where id = p_approval_id;
    end if;
    update sales set discount_approved_by = v_approved_by where id = v_sale_id;
  end if;

  -- In an exchange (record_exchange, 0077) the returned items' credit pays
  -- first, as an 'exchange' payment; the payments cover the rest.
  v_credit := nullif(current_setting('acestock.exchange_credit', true), '')::numeric;
  if v_credit is not null and v_credit > 0 then
    if v_credit > v_total + 0.005 then
      raise exception 'The return ($%) is more than the new items ($%): give the difference back on the return',
        to_char(v_credit, 'FM999999990.00'), to_char(v_total, 'FM999999990.00');
    end if;
    insert into sale_payments (sale_id, method, amount) values (v_sale_id, 'exchange', v_credit);
    v_paid := v_credit;
  end if;

  if p_payments is not null then
    for v_pay in select * from jsonb_array_elements(p_payments)
    loop
      v_method := v_pay->>'method';
      v_amount := (v_pay->>'amount')::numeric;
      v_gc     := nullif(v_pay->>'gift_card_id', '')::uuid;

      if v_amount is null or v_amount <= 0 then raise exception 'Payment amount must be positive'; end if;
      if v_method not in ('cash', 'credit', 'gift_card', 'store_credit', 'check') then raise exception 'Invalid payment method "%"', v_method; end if;

      if v_method = 'gift_card' then
        if v_gc is null then raise exception 'Gift card payment needs a gift_card_id'; end if;
        select coalesce(sum(amount), 0) into v_bal from gift_card_txns where gift_card_id = v_gc;
        if v_bal < v_amount then raise exception 'Gift card balance % is less than %', v_bal, v_amount; end if;
        insert into gift_card_txns (gift_card_id, amount, reason, sale_id) values (v_gc, -v_amount, 'redeem', v_sale_id);
        insert into sale_payments (sale_id, method, amount, gift_card_id) values (v_sale_id, 'gift_card', v_amount, v_gc);
        select coalesce(sum(amount), 0) into v_bal from gift_card_txns where gift_card_id = v_gc;
        if v_bal <= 0 then update gift_cards set customer_id = null where id = v_gc; end if;
      elsif v_method = 'check' then
        if not coalesce(v_checks, false) then
          raise exception 'This shop doesn''t take checks: turn them on in Settings first';
        end if;
        v_check_no := require_check_number(v_pay->>'check_number');
        insert into sale_payments (sale_id, method, amount, check_number) values (v_sale_id, 'check', v_amount, v_check_no);
      elsif v_method = 'store_credit' then
        if p_customer_id is null then raise exception 'Store credit needs a customer on the sale'; end if;
        select coalesce(sum(amount), 0) into v_bal from store_credit_txns where customer_id = p_customer_id;
        if v_bal < v_amount then raise exception 'Store credit balance % is less than %', v_bal, v_amount; end if;
        insert into store_credit_txns (customer_id, amount, reason, sale_id) values (p_customer_id, -v_amount, 'redeem', v_sale_id);
        insert into sale_payments (sale_id, method, amount) values (v_sale_id, 'store_credit', v_amount);
      else
        insert into sale_payments (sale_id, method, amount) values (v_sale_id, v_method, v_amount);
      end if;

      v_paid := v_paid + v_amount;
    end loop;
  end if;

  if abs(v_paid - v_total) > 0.005 then
    raise exception 'Payments ($%) must equal the sale total ($%). The total may have changed: go back and check the ticket.',
      to_char(v_paid, 'FM999999990.00'), to_char(v_total, 'FM999999990.00');
  end if;

  select count(*) into v_count from sale_payments where sale_id = v_sale_id;
  update sales
     set subtotal = v_subtotal,
         tax = v_tax,
         tax_rate = v_rate,
         payment_method = case
           when v_count = 0 then null
           when v_count = 1 then (select method from sale_payments where sale_id = v_sale_id limit 1)
           else 'split'
         end
   where id = v_sale_id;

  return v_sale_id;
end;
$function$;

CREATE OR REPLACE FUNCTION public.quote_sale(p_lines jsonb, p_customer_id uuid, p_ticket jsonb DEFAULT NULL::jsonb, p_approval_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_line        jsonb;
  v_index       integer;
  v_problems    jsonb := '[]'::jsonb;
  v_problem     text;
  v_product     uuid;
  v_unit        uuid;
  v_job         uuid;
  v_gc          uuid;
  v_qty         integer;
  v_serialized  boolean;
  v_unit_status text;
  v_unit_prod   uuid;
  v_job_status  text;
  v_job_paid    uuid;
  v_block       boolean;
  v_short       record;
  v_totals      jsonb;
  v_exempt_id   text;
  v_location    uuid := current_location_id();
  v_unit_at     uuid;
begin
  perform require_staff();
  perform require_cents_each(p_lines, 'unit_price', 'Price');
  if p_lines is null or jsonb_array_length(p_lines) = 0 then
    raise exception 'A sale needs at least one line';
  end if;
  if p_customer_id is not null
     and not exists (select 1 from customers where id = p_customer_id) then
    raise exception 'Unknown customer_id %', p_customer_id;
  end if;
  v_exempt_id := customer_tax_exempt_id(p_customer_id);

  for v_line, v_index in select value, ordinality - 1 from jsonb_array_elements(p_lines) with ordinality
  loop
    perform require_sale_line(v_line);
  end loop;
  v_totals := sale_totals(p_lines, sale_ticket_with_customer(p_ticket, p_customer_id), v_exempt_id is not null);

  for v_line, v_index in select value, ordinality - 1 from jsonb_array_elements(p_lines) with ordinality
  loop
    v_product := nullif(v_line->>'product_id', '')::uuid;
    v_unit    := nullif(v_line->>'product_unit_id', '')::uuid;
    v_job     := nullif(v_line->>'string_job_id', '')::uuid;
    v_gc      := nullif(v_line->>'gift_card_id', '')::uuid;
    v_qty     := (v_line->>'qty')::integer;
    v_problem := null;

    if v_product is not null then
      select is_serialized into v_serialized from products where id = v_product;
      if v_serialized is null then
        v_problem := 'This item is no longer in the catalog';
      elsif v_serialized then
        select status, product_id, location_id into v_unit_status, v_unit_prod, v_unit_at from product_units where id = v_unit;
        if v_unit is null then
          v_problem := 'This item is tracked by unit: scan the unit being sold';
        elsif v_qty <> 1 then
          v_problem := 'Items tracked by unit sell one per line';
        elsif v_unit_status is null then
          v_problem := 'This unit is no longer on file';
        elsif v_unit_prod <> v_product then
          v_problem := 'This unit belongs to a different product';
        elsif v_unit_status <> 'in_stock' then
          v_problem := format('This unit is no longer in stock (%s)', replace(v_unit_status, '_', ' '));
        elsif v_unit_at <> v_location then
          v_problem := format('This frame is recorded at %s: transfer it here first',
                              (select name from locations where id = v_unit_at));
        end if;
      end if;

    elsif v_job is not null then
      select status, paid_sale_id into v_job_status, v_job_paid from string_jobs where id = v_job;
      if not found then
        v_problem := 'This string job is no longer on file';
      elsif v_qty <> 1 then
        v_problem := 'A string job is charged once per line';
      elsif v_job_status = 'cancelled' then
        v_problem := 'This string job was cancelled';
      elsif v_job_paid is not null then
        v_problem := 'This string job is already paid';
      elsif exists (select 1 from jsonb_array_elements(p_lines) with ordinality o(l, n)
                     where n - 1 < v_index and nullif(l->>'string_job_id', '')::uuid = v_job) then
        v_problem := 'This string job is on the ticket more than once';
      end if;

    elsif not exists (select 1 from gift_cards where id = v_gc) then
      v_problem := 'This gift card is no longer on file';
    end if;

    if v_problem is not null then
      v_problems := v_problems || jsonb_build_array(jsonb_build_object('line', v_index, 'message', v_problem));
    end if;
  end loop;

  -- Overselling blocked: everything of one product on the ticket, against what's
  -- on hand, reported on that product's first line.
  select block_oversell into v_block from settings where id = true;
  if v_block then
    for v_short in
      select t.product_id, min(t.n) - 1 as first_line, sum(t.qty) as wanted,
             (select coalesce(sum(qty), 0) from inventory_txns i
               where i.product_id = t.product_id and i.location_id = v_location) as on_hand
        from (select nullif(l->>'product_id', '')::uuid as product_id, (l->>'qty')::integer as qty, n
                from jsonb_array_elements(p_lines) with ordinality o(l, n)) t
        join products p on p.id = t.product_id and not p.is_serialized
       group by t.product_id
      having sum(t.qty) > (select coalesce(sum(qty), 0) from inventory_txns i
               where i.product_id = t.product_id and i.location_id = v_location)
       order by min(t.n)
    loop
      v_problems := v_problems || jsonb_build_array(jsonb_build_object(
        'line', v_short.first_line,
        'message', format('Not enough stock: %s on hand, %s on this ticket', trim_scale(v_short.on_hand), v_short.wanted)));
    end loop;
  end if;

  -- Ticket-wide: the staff limit.
  v_problem := discount_approval_problem(v_totals, p_approval_id);
  if v_problem is not null then
    v_problems := v_problems || jsonb_build_array(jsonb_build_object('line', null, 'message', v_problem));
  end if;

  return v_totals || jsonb_build_object('problems', v_problems, 'tax_exempt_id', v_exempt_id);
end;
$function$;

CREATE OR REPLACE FUNCTION public.record_refund(p_sale_id uuid, p_lines jsonb, p_payments jsonb, p_reason text, p_note text, p_method_change_reason text DEFAULT NULL::text, p_approval_id uuid DEFAULT NULL::uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_refund_id  uuid := gen_random_uuid();
  v_customer   uuid;
  v_rate       numeric := 0;
  v_sale_tax   numeric := 0;
  v_line       jsonb;
  v_pay        jsonb;
  v_sl_id      uuid;
  v_qty        integer;
  v_sl         record;
  v_returned   integer;
  v_sub        numeric := 0;
  v_tax        numeric := 0;
  v_total      numeric := 0;
  v_paid       numeric := 0;
  v_method     text;
  v_amount     numeric;
  v_gc         uuid;
  v_changed    text[];
  v_check_no   text;
  v_unit_to     text;
  v_unit_reason text;
  v_unit        product_units%rowtype;
  v_job         string_jobs%rowtype;
  v_price       numeric;
  v_taxable     numeric := 0;
  v_load_cards  uuid[] := '{}';
  v_card_left   numeric;
  v_approver    uuid;
  v_rest        numeric;
  v_source      record;
  v_take        numeric;
  v_load_total  numeric := 0;
  v_load_lines  uuid[] := '{}';
  v_approved    record;
begin
  perform require_cents_each(p_payments, 'amount', 'Refund amount');
  -- The jobs whose charges come back are locked before the sale, the order
  -- change_paid_string_job takes them in (job, then its sales), so a refund
  -- and a string change on the same job queue instead of deadlocking (0079).
  perform 1 from string_jobs
   where id in (select sl.string_job_id from sale_lines sl
                 where sl.sale_id = p_sale_id and sl.string_job_id is not null
                   and sl.id in (select nullif(l->>'sale_line_id', '')::uuid
                                   from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) l))
   order by id for update;
  -- Locking the sale serializes refunds of the same sale, so remaining
  -- quantities, tax and per-method amounts below can't be raced.
  select customer_id, coalesce(tax_rate, 0), coalesce(tax, 0)
    into v_customer, v_rate, v_sale_tax
    from sales where id = p_sale_id
    for update;
  if not found then raise exception 'Unknown sale %', p_sale_id; end if;
  if p_lines is null or jsonb_array_length(p_lines) = 0 then raise exception 'A refund needs at least one line'; end if;

  insert into refunds (id, sale_id, reason, note)
  values (v_refund_id, p_sale_id, nullif(trim(p_reason), ''), nullif(trim(p_note), ''));

  for v_line in select * from jsonb_array_elements(p_lines)
  loop
    v_sl_id := (v_line->>'sale_line_id')::uuid;
    v_qty   := (v_line->>'qty')::integer;
    if v_qty is null or v_qty <= 0 then raise exception 'Return quantity must be positive'; end if;

    select * into v_sl from sale_lines where id = v_sl_id and sale_id = p_sale_id;
    if not found then raise exception 'Line % is not part of sale %', v_sl_id, p_sale_id; end if;
    if v_sl.product_id is null and v_sl.string_job_id is null and v_sl.gift_card_id is null then
      raise exception 'Only product, stringing and gift card lines can be returned';
    end if;
    if v_sl.gift_card_id is not null and v_qty <> v_sl.qty then
      raise exception 'A gift card load is refunded whole';
    end if;
    if v_sl.string_job_id is not null and v_qty <> 1 then
      raise exception 'A stringing charge is refunded whole (qty 1)';
    end if;
    if v_sl.product_unit_id is not null and v_qty <> 1 then
      raise exception 'A racquet frame is returned one at a time (qty 1)';
    end if;

    select coalesce(sum(rl.qty), 0) into v_returned from refund_lines rl where rl.sale_line_id = v_sl_id and rl.kind = 'return';
    if v_qty > v_sl.qty - v_returned then
      raise exception 'Cannot return % of line (only % remaining)', v_qty, v_sl.qty - v_returned;
    end if;

    -- A stringing charge gives back what's left of it: its price less any
    -- string-change give-backs already made against it (0043).
    v_price := v_sl.unit_price;
    if v_sl.string_job_id is not null then
      v_price := v_price - coalesce((select sum(rl.qty * rl.unit_price) from refund_lines rl
                                      where rl.sale_line_id = v_sl_id and rl.kind = 'string_change'), 0);
      if v_price <= 0 then
        raise exception 'Nothing is left to refund on this stringing charge: string changes already gave it back';
      end if;
    end if;

    insert into refund_lines (refund_id, sale_line_id, qty, unit_price)
    values (v_refund_id, v_sl_id, v_qty, v_price);

    if v_sl.gift_card_id is not null then
      -- Only a load the card still holds in full comes back off it.
      perform 1 from gift_cards where id = v_sl.gift_card_id for update;
      select coalesce(sum(amount), 0) into v_card_left from gift_card_txns where gift_card_id = v_sl.gift_card_id;
      if v_card_left < v_qty * v_price then
        raise exception 'Gift card % has $% left of this $% load: only an unused load can be refunded',
          (select code from gift_cards where id = v_sl.gift_card_id), to_char(v_card_left, 'FM999999990.00'),
          to_char(v_qty * v_price, 'FM999999990.00');
      end if;
      insert into gift_card_txns (gift_card_id, amount, reason, sale_id)
      values (v_sl.gift_card_id, -(v_qty * v_price), 'load refund', p_sale_id);
      if v_card_left - v_qty * v_price <= 0 then
        update gift_cards set customer_id = null where id = v_sl.gift_card_id;
      end if;
      v_load_cards := v_load_cards || v_sl.gift_card_id;
      v_load_total := v_load_total + v_qty * v_price;
      v_load_lines := v_load_lines || v_sl.id;
    elsif v_sl.string_job_id is not null then
      -- The job stays on record, marked refunded. One not started yet is
      -- cancelled; one strung and waiting is delivered first.
      select * into v_job from string_jobs where id = v_sl.string_job_id for update;
      if v_sl.kind = 'string_change' then
        -- A string change's charge (0043) comes back once the job's own charge
        -- has (0079), or on its own once the job is delivered (0084). Either
        -- way it leaves the job as it is: refunding it alone would otherwise
        -- cancel a job that's still paid for.
        if v_job.refund_id is null and v_job.status <> 'delivered' then
          raise exception 'This is a string change on job J%: refund the job''s own charge first, or deliver the job',
            v_job.job_number;
        end if;
      else
        if v_job.status = 'complete' then
          raise exception 'String job J% is strung and waiting: deliver it before refunding its charge', v_job.job_number;
        end if;
        if v_job.status = 'entered' then
          update string_jobs
             set status = 'cancelled', cancelled_at = now(), cancelled_by = auth.uid()
           where id = v_job.id;
        end if;
        if v_job.refund_id is null then
          update string_jobs set refunded_at = now(), refund_id = v_refund_id where id = v_job.id;
        end if;
      end if;
    elsif v_sl.product_unit_id is null then
      -- Returned stock goes back on hand.
      insert into inventory_txns (txn_type, product_id, qty, sale_id)
      values ('return', v_sl.product_id, v_qty, p_sale_id);
    else
      -- A returned frame goes back in stock, or is retired if it's damaged.
      v_unit_to     := coalesce(nullif(v_line->>'unit_status', ''), 'in_stock');
      v_unit_reason := nullif(btrim(coalesce(v_line->>'unit_reason', '')), '');
      if v_unit_to not in ('in_stock', 'retired') then
        raise exception 'A returned frame goes back in stock or is retired (not "%")', v_unit_to;
      end if;
      if char_length(coalesce(v_unit_reason, '')) > 200 then
        raise exception 'Keep the reason to 200 characters';
      end if;

      select * into v_unit from product_units where id = v_sl.product_unit_id for update;
      if v_unit.status <> 'sold' or v_unit.sale_id is distinct from p_sale_id then
        raise exception 'This frame isn''t sold on this sale any more (it''s %)', replace(v_unit.status, '_', ' ');
      end if;
      if exists (select 1 from string_jobs j join customer_rackets r on r.id = j.customer_racket_id
                  where r.product_unit_id = v_unit.id and r.is_active and j.status in ('entered', 'complete')) then
        raise exception 'This racquet has a string job open: deliver or cancel it before returning the frame';
      end if;

      perform set_config('acestock.unit_status_reason', coalesce(v_unit_reason, 'Returned'), true);
      perform set_config('acestock.unit_refund_id', v_refund_id::text, true);
      update product_units
         set status = v_unit_to, sale_id = null, customer_id = null, location_id = current_location_id(),
             updated_at = now()
       where id = v_unit.id;
      perform set_config('acestock.unit_status_reason', '', true);
      perform set_config('acestock.unit_refund_id', '', true);

      -- It's no longer the customer's racquet.
      update customer_rackets set is_active = false where product_unit_id = v_unit.id and is_active;
    end if;

    v_sub := v_sub + v_qty * v_price;
    if v_sl.taxable then
      v_taxable := v_taxable + v_qty * v_price;
    end if;
  end loop;

  -- A gift card load comes back only with an admin: signed in here, or their
  -- one-time approval (used up by this refund).
  if cardinality(v_load_cards) > 0 and not is_admin() then
    if p_approval_id is null then
      raise exception 'Refunding a gift card load needs an admin''s approval';
    end if;
    select a.refund_id is null and a.expires_at > now() as usable, a.approved_by, a.sale_id, a.amount,
           a.sale_line_ids
      into v_approved
      from refund_approvals a where a.id = p_approval_id
      for update;
    if not found or not coalesce(v_approved.usable, false) then
      raise exception 'The admin approval has expired or been used: ask again';
    end if;
    -- The approval covers one sale's loads, for the amount the admin saw.
    if v_approved.sale_id is distinct from p_sale_id then
      raise exception 'The admin approved a refund on another sale: ask again';
    end if;
    if abs(v_approved.amount - v_load_total) > 0.005 then
      raise exception 'The admin approved refunding $% of gift card loads, not $%: ask again',
        to_char(v_approved.amount, 'FM999999990.00'), to_char(v_load_total, 'FM999999990.00');
    end if;
    -- ...and the very loads they were shown, not another card for the same amount (0083).
    if (select coalesce(array_agg(x order by x), '{}') from unnest(v_approved.sale_line_ids) x)
       is distinct from (select coalesce(array_agg(x order by x), '{}') from unnest(v_load_lines) x) then
      raise exception 'The admin approved refunding other gift card loads on this sale: ask again';
    end if;
    v_approver := v_approved.approved_by;
    update refund_approvals set refund_id = v_refund_id where id = p_approval_id;
    update refunds set approved_by = v_approver where id = v_refund_id;
  elsif cardinality(v_load_cards) > 0 then
    update refunds set approved_by = auth.uid() where id = v_refund_id;
  end if;

  -- Tax on everything taxable refunded so far (rounded once), minus tax
  -- already refunded, never beyond what the sale charged. Only lines the sale
  -- taxed count (stringing may be untaxed).
  v_tax   := sale_refund_tax(p_sale_id, v_taxable, v_refund_id);
  v_total := v_sub + v_tax;
  update refunds set subtotal = v_sub, tax = v_tax where id = v_refund_id;

  if p_payments is not null then
    for v_pay in select * from jsonb_array_elements(p_payments)
    loop
      v_method := v_pay->>'method';
      v_amount := (v_pay->>'amount')::numeric;
      v_gc     := nullif(v_pay->>'gift_card_id', '')::uuid;
      if v_amount is null or v_amount <= 0 then raise exception 'Refund amount must be positive'; end if;
      if v_method not in ('cash', 'credit', 'gift_card', 'store_credit', 'check') then raise exception 'Invalid refund method "%"', v_method; end if;
      v_check_no := null;

      if v_method = 'gift_card' then
        if v_gc is null then raise exception 'Gift card refund needs a gift_card_id'; end if;
        if v_gc = any (v_load_cards) then
          raise exception 'A refunded load can''t go back onto the same gift card';
        end if;
        insert into gift_card_txns (gift_card_id, amount, reason, sale_id) values (v_gc, v_amount, 'refund', p_sale_id);
      elsif v_method = 'check' then
        -- A refund check: allowed while the shop takes checks, or when the sale
        -- itself was paid by check (even after checks were turned off).
        if not coalesce((select accept_checks from settings where id = true), false)
           and not exists (select 1 from sale_payments where sale_id = p_sale_id and method = 'check') then
          raise exception 'This shop doesn''t take checks: turn them on in Settings first';
        end if;
        v_check_no := require_check_number(v_pay->>'check_number');
      elsif v_method = 'store_credit' then
        if v_customer is null then raise exception 'Store credit refund needs a customer on the sale'; end if;
        insert into store_credit_txns (customer_id, amount, reason, sale_id) values (v_customer, v_amount, 'refund', p_sale_id);
      end if;

      insert into refund_payments (refund_id, method, amount, gift_card_id, check_number)
      values (v_refund_id, v_method, v_amount, v_gc, v_check_no);
      v_paid := v_paid + v_amount;
    end loop;
  end if;

  -- In an exchange (record_exchange, 0077) what isn't given back goes toward
  -- the new items, as 'exchange' refund payments. Each one records the
  -- payment type (a gift card by card) it came out of, up to what that type
  -- can still give back, taken cash, credit, gift card, store credit, check
  -- (0082). What no type covers stays an 'exchange' payment with no source.
  if coalesce(current_setting('acestock.exchange_id', true), '') <> '' then
    v_rest := v_total - v_paid;
    if v_rest < -0.005 then
      raise exception 'The money back ($%) is more than the return ($%)',
        to_char(v_paid, 'FM999999990.00'), to_char(v_total, 'FM999999990.00');
    end if;
    for v_source in
      select paid.method, paid.card, greatest(paid.amount - coalesce(back.amount, 0), 0) as left_amount
        from (select coalesce(sp.source_method, sp.method) as method,
                     case when coalesce(sp.source_method, sp.method) = 'gift_card'
                          then coalesce(sp.source_gift_card_id, sp.gift_card_id) end as card,
                     sum(sp.amount) as amount
                from sale_payments sp
               where sp.sale_id = p_sale_id and coalesce(sp.source_method, sp.method) <> 'exchange'
               group by 1, 2) paid
        left join (select coalesce(rp.source_method, rp.method) as method,
                          case when coalesce(rp.source_method, rp.method) = 'gift_card'
                               then coalesce(rp.source_gift_card_id, rp.gift_card_id) end as card,
                          sum(rp.amount) as amount
                     from refund_payments rp join refunds r on r.id = rp.refund_id
                    where r.sale_id = p_sale_id
                    group by 1, 2) back
          on back.method = paid.method and back.card is not distinct from paid.card
       order by array_position(array['cash', 'credit', 'gift_card', 'store_credit', 'check'], paid.method), paid.card
    loop
      exit when v_rest <= 0.005;
      v_take := least(v_rest, v_source.left_amount);
      if v_take > 0.005 then
        insert into refund_payments (refund_id, method, amount, source_method, source_gift_card_id)
        values (v_refund_id, 'exchange', v_take, v_source.method, v_source.card);
        v_paid := v_paid + v_take;
        v_rest := v_rest - v_take;
      end if;
    end loop;
    if v_rest > 0.005 then
      insert into refund_payments (refund_id, method, amount) values (v_refund_id, 'exchange', v_rest);
      v_paid := v_paid + v_rest;
    end if;
  end if;

  if abs(v_paid - v_total) > 0.005 then
    raise exception 'Refund payments (%) must equal the refund total (%)', v_paid, v_total;
  end if;

  -- A payment type this refund sends more to than the sale took that way (net
  -- of earlier refunds) is a payment-type change; a reason, if given, is kept
  -- with it (0093: no longer required).
  v_changed := refund_method_overages(p_sale_id, v_refund_id);

  if cardinality(v_changed) > 0 then
    update refunds
       set method_changed_to = v_changed,
           method_change_reason = nullif(trim(p_method_change_reason), '')
     where id = v_refund_id;
  end if;

  return v_refund_id;
end;
$function$;

CREATE OR REPLACE FUNCTION public.adjust_stock(p_product_id uuid, p_qty numeric, p_note text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_id         uuid := gen_random_uuid();
  v_serialized boolean;
  v_name       text;
  v_on_hand    numeric;
begin
  perform require_half_units(p_qty, 'Quantity');
  if p_qty is null or p_qty = 0 then
    raise exception 'Adjustment quantity must be non-zero';
  end if;
  -- Lock the product, so a sale of the same item waits (and vice versa).
  select is_serialized, trim(coalesce(brand || ' ', '') || name) into v_serialized, v_name
    from products where id = p_product_id
    for no key update;
  if not found then
    raise exception 'Unknown product_id %', p_product_id;
  end if;
  if v_serialized then
    raise exception '% is tracked by unit; its stock is the units in stock, not an adjustable count', v_name;
  end if;

  if p_qty < 0 and coalesce((select block_oversell from settings where id), false) then
    select coalesce(sum(qty), 0) into v_on_hand from inventory_txns
     where product_id = p_product_id and location_id = current_location_id();
    if v_on_hand + p_qty < 0 then
      raise exception 'Only % of % on hand; this would take it to %',
        trim_scale(v_on_hand), v_name, trim_scale(v_on_hand + p_qty);
    end if;
  end if;

  insert into inventory_txns (id, txn_type, product_id, qty, note)
  values (v_id, 'adjust', p_product_id, p_qty, nullif(trim(p_note),''));
  return v_id;
end;
$function$;

CREATE OR REPLACE FUNCTION public.hold_ticket(p_name text, p_customer_id uuid, p_ticket jsonb, p_id uuid DEFAULT NULL::uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_hours   integer;
  v_id      uuid;
  v_expires timestamptz;
begin
  perform require_staff();
  if nullif(trim(p_name), '') is null then
    raise exception 'Give the held ticket a name';
  end if;
  if char_length(trim(p_name)) > 60 then
    raise exception 'A held ticket''s name can be at most 60 characters';
  end if;
  if jsonb_typeof(p_ticket->'lines') is distinct from 'array' or jsonb_array_length(p_ticket->'lines') = 0 then
    raise exception 'There''s nothing on the ticket to hold';
  end if;

  delete from held_tickets where expires_at <= now();
  select held_ticket_hours into v_hours from settings where id = true;
  v_expires := now() + make_interval(hours => coalesce(v_hours, 72));

  if p_id is not null then
    update held_tickets
       set name = trim(p_name), customer_id = p_customer_id, ticket = p_ticket, held_at = now(), expires_at = v_expires,
           location_id = current_location_id()
     where id = p_id
    returning id into v_id;
    if v_id is null then
      raise exception 'That held ticket was recalled at another register or has expired';
    end if;
    return v_id;
  end if;

  insert into held_tickets (name, customer_id, ticket, expires_at)
  values (trim(p_name), p_customer_id, p_ticket, v_expires)
  returning id into v_id;
  return v_id;
end;
$function$;

CREATE OR REPLACE FUNCTION public.recall_held_ticket(p_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_held  held_tickets;
  v_store text;
begin
  perform require_staff();
  delete from held_tickets where id = p_id and expires_at > now() and location_id = current_location_id()
  returning * into v_held;
  if v_held.id is null then
    select l.name into v_store
      from held_tickets t join locations l on l.id = t.location_id
     where t.id = p_id and t.expires_at > now();
    if found then
      raise exception 'That ticket was held at %: recall it there', v_store;
    end if;
    raise exception 'That held ticket was recalled at another register or has expired';
  end if;
  return jsonb_build_object(
    'name', v_held.name, 'customer_id', v_held.customer_id, 'ticket', v_held.ticket,
    'held_by', v_held.held_by, 'held_at', v_held.held_at);
end;
$function$;
