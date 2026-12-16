-- =============================================================================
-- 0151_group_discount_record.sql — group discounts on a changed price
-- (AceStock, 6B leftovers from the 6E code review: finding 16)
--
-- A group's percent comes off the catalog price, not the typed one (0139).
-- When staff typed another price, two things were a little off; the money was
-- always right:
--   1. The sale kept the group's percent, so a $20 string sold at $18 with $2
--      off read "10% off". It now keeps what came off this line: "$2.00 off".
--   2. When the typed price was below the group's discount, only the part that
--      fitted was added back before measuring against the staff limit, so it
--      counted too much against staff. All of the group's discount is now.
--
-- Both functions are restated from 0139 with only those changes. Re-runnable.
-- =============================================================================

create or replace function group_line_price(p_line jsonb, p_customer_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_group_id uuid := nullif(p_line->>'group_id', '')::uuid;
  v_group    customer_groups%rowtype;
  v_price    numeric;
  v_labor    numeric;
  v_list     numeric;
  v_each     numeric;
  v_full     numeric;  -- the group's whole cut, before it's held to the line's price
  v_entered  numeric;
begin
  if v_group_id is null then
    return null;
  end if;
  if nullif(p_line->>'gift_card_id', '') is not null then
    raise exception 'A gift card sale can''t have a group price';
  end if;
  select * into v_group from customer_groups where id = v_group_id;
  if not found then
    raise exception 'That group is no longer on file: take the group price off and try again';
  end if;
  if not v_group.is_active then
    raise exception '% is no longer active: take the group price off and try again', v_group.name;
  end if;
  if p_customer_id is null
     or not exists (select 1 from customer_group_members m
                     where m.group_id = v_group_id and m.customer_id = p_customer_id) then
    raise exception 'The customer on this ticket isn''t in %: take the group price off and try again', v_group.name;
  end if;

  v_price := (p_line->>'unit_price')::numeric;
  if nullif(p_line->>'product_id', '') is not null then
    -- Off the catalog price, never the typed one, so typing a higher price
    -- can't make the group take more off (0139); and never more than the line.
    select sell_price into v_list from products where id = nullif(p_line->>'product_id', '')::uuid;
    v_entered := v_group.product_discount_percent / 100;
    v_full := discount_each(coalesce(v_list, v_price), v_entered);
    v_each := least(v_price, v_full);
    -- What's saved must describe what came off this line's price: at a typed
    -- price, 10% of the catalog price isn't 10% of the line (0151).
    if v_each <> discount_each(v_price, v_entered) then
      v_entered := case when v_each > 1 then v_each when v_price > 0 then round(v_each / v_price, 4) end;
    end if;
  elsif nullif(p_line->>'string_job_id', '') is not null and v_group.stringing_labor_price is not null then
    select labor_price into v_labor from string_jobs where id = nullif(p_line->>'string_job_id', '')::uuid;
    v_full := greatest(0, coalesce(v_labor, 0) - v_group.stringing_labor_price);
    v_each := least(v_price, v_full);
    v_entered := case when v_each > 1 then v_each when v_price > 0 then round(v_each / v_price, 4) end;
  else
    v_each := 0;
  end if;
  if v_each <= 0 then
    return null;
  end if;
  if coalesce(nullif(p_line->>'discount', '')::numeric, 0) <> 0 then
    raise exception 'A line with a group price can''t take another line discount: take the group price off, or use a ticket discount';
  end if;
  return jsonb_build_object('group_id', v_group.id, 'each', v_each, 'full_each', v_full, 'entered', v_entered,
                            'reason', 'Group: ' || v_group.name);
end;
$function$;

create or replace function sale_totals(p_lines jsonb, p_ticket jsonb DEFAULT NULL::jsonb, p_tax_exempt boolean DEFAULT false)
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
  select tax_rate, tax_stringing, staff_discount_cap into v_rate, v_tax_string, v_cap from settings where id = true;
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
