-- =============================================================================
-- 0125_purchase_order_email_review_fixes.sql — resending and stale purchase
-- order emails (AceStock, Phase 4C review)
--
-- Before:
--   • Send again on a purchase order email only needed staff access: it skipped
--     the admin rule, the order's status and its 5-an-hour cap, and re-sent the
--     email as first written.
--   • The send-time check only looked at ready notices, so an order cancelled or
--     closed in the minutes before the sender ran was still emailed.
--   • The printed order names the vendor's contact; the email didn't.
-- Now:
--   1. resend_notification (as in 0088): a purchase order email is resent only by
--      an admin, only while the order is a draft or sent, within its 5 an hour,
--      and with the email rebuilt from the order as it is now.
--   2. notification_stale_reason(message): the ready-notice checks as before,
--      plus "the order was cancelled/closed". claim_notifications (as in 0106)
--      calls it instead of job_ready_stale_reason.
--   3. purchase_order_email_content (as in 0123) adds "Attention: <contact>".
-- Re-runnable.
-- =============================================================================

-- 1. Resending -------------------------------------------------------------------
create or replace function resend_notification(p_id uuid)
returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_row      notifications%rowtype;
  v_customer customers%rowtype;
  v_status   text;
  v_to       text;
  v_finished boolean;
  v_po       purchase_orders%rowtype;
  v_content  jsonb;
begin
  perform require_staff();
  select * into v_row from notifications where id = p_id for update;
  if not found then
    raise exception 'Unknown message %', p_id;
  end if;
  if v_row.status = 'sent' then
    raise exception 'This message was already sent';
  end if;
  if v_row.status = 'sending' and v_row.sending_at >= now() - interval '10 minutes' then
    raise exception 'This message is being sent now; try again in a few minutes';
  end if;
  v_finished := v_row.status in ('failed', 'skipped');
  v_to := v_row.to_address;

  if v_row.kind = 'job_ready' then
    select status into v_status from string_jobs where id = v_row.string_job_id;
    if v_status is null then
      raise exception 'The job was deleted, so there''s nothing to tell the customer';
    end if;
    if v_status <> 'complete' then
      raise exception 'The job is %, so the ready message can''t be sent', v_status;
    end if;
    select * into v_customer from customers where id = v_row.customer_id;
    if not found or not v_customer.is_active then
      raise exception 'This customer is inactive, so they aren''t sent messages';
    end if;
    if v_row.channel = 'email' then
      if not v_customer.email_opt_in or not is_valid_email(v_customer.email) then
        raise exception '% has opted out of emails', v_customer.first_name;
      end if;
      v_to := btrim(v_customer.email);
    else
      if not v_customer.sms_opt_in or phone_e164(v_customer.phone_number) is null then
        raise exception '% has opted out of texts', v_customer.first_name;
      end if;
      v_to := phone_e164(v_customer.phone_number);
    end if;
  end if;

  -- A purchase order email (0125): admins only, while the order is a draft or
  -- sent, within the order's 5 an hour, and rebuilt from the order as it is now.
  if v_row.kind = 'purchase_order' then
    perform require_purchasing_admin();
    select * into v_po from purchase_orders where id = v_row.purchase_order_id;
    if not found then
      raise exception 'The purchase order was deleted, so there''s nothing to send';
    end if;
    if v_po.status not in ('draft', 'sent') then
      raise exception 'PO-% is %; it can''t be emailed', v_po.number, v_po.status using errcode = '22023';
    end if;
    -- Each email to the order in the last hour, and each time it was sent again.
    if (select coalesce(sum(1 + resend_count), 0) from notifications
         where purchase_order_id = v_po.id
           and greatest(created_at, coalesce(finished_at, created_at)) > now() - interval '1 hour') >= 5 then
      raise exception 'PO-% was already emailed 5 times in the last hour; try again later', v_po.number
        using errcode = '22023';
    end if;
    v_content := purchase_order_email_content(v_po.id);
    update notifications set body = v_content ->> 'text', html = v_content ->> 'html' where id = p_id;
  end if;

  -- A finished message is a new send (new key); a waiting or stuck one is the
  -- same send, so if it did go out, the email service drops the repeat.
  update notifications
     set status = 'queued', to_address = v_to, error = null, provider_id = null,
         sending_at = null, finished_at = null, attempts = 0,
         resend_count = resend_count + case when v_finished then 1 else 0 end
   where id = p_id;
  return p_id;
end;
$$;
revoke all on function resend_notification(uuid) from public, anon;
grant execute on function resend_notification(uuid) to authenticated;

-- 2. Stale messages at send time ----------------------------------------------------
create or replace function notification_stale_reason(p_message notifications)
returns text
language plpgsql
stable
set search_path = public, pg_temp
as $$
declare
  v_po purchase_orders%rowtype;
begin
  if p_message.kind = 'purchase_order' then
    select * into v_po from purchase_orders where id = p_message.purchase_order_id;
    if not found then
      return 'The purchase order was deleted, so the email wasn''t sent';
    end if;
    if v_po.status not in ('draft', 'sent') then
      return format('PO-%s was %s, so the email wasn''t sent', v_po.number, v_po.status);
    end if;
    return null;
  end if;
  return job_ready_stale_reason(p_message);
end;
$$;
revoke all on function notification_stale_reason(notifications) from public, anon, authenticated;

create or replace function claim_notifications(
  p_string_job_id uuid default null,
  p_sale_id       uuid default null,
  p_limit         integer default 20,
  p_id            uuid default null
)
returns setof notifications
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_row    notifications%rowtype;
  v_reason text;
begin
  for v_row in
    select n.*
      from notifications n
     where (n.status = 'queued' or (n.status = 'sending' and n.sending_at < now() - interval '10 minutes'))
       and (p_string_job_id is null or n.string_job_id = p_string_job_id)
       and (p_sale_id is null or n.sale_id = p_sale_id)
       and (p_id is null or n.id = p_id)
     order by n.created_at
     limit least(greatest(coalesce(p_limit, 20), 1), 100)
     for update skip locked
  loop
    if v_row.attempts >= notification_max_attempts() then
      update notifications
         set status = 'failed', finished_at = now(),
             error = format('Gave up after %s tries; use Send again to try once more', v_row.attempts)
       where id = v_row.id
      returning * into v_row;
      -- Returned so the sender can tell staff (0106); it isn't sent.
      return next v_row;
      continue;
    end if;
    v_reason := notification_stale_reason(v_row);
    if v_reason is not null then
      update notifications
         set status = 'skipped', finished_at = now(), error = v_reason
       where id = v_row.id
      returning * into v_row;
      -- Returned so the sender can tell staff why (0106); it isn't sent.
      return next v_row;
      continue;
    end if;
    update notifications
       set status = 'sending', sending_at = now(), attempts = attempts + 1, error = null
     where id = v_row.id
    returning * into v_row;
    return next v_row;
  end loop;
end;
$$;
revoke all on function claim_notifications(uuid, uuid, integer, uuid) from public, anon, authenticated;
grant execute on function claim_notifications(uuid, uuid, integer, uuid) to service_role;

-- 3. The email names the vendor's contact ------------------------------------------
create or replace function purchase_order_email_content(p_po_id uuid)
returns jsonb
language plpgsql
stable
set search_path = public, pg_temp
as $$
declare
  v_po        purchase_orders%rowtype;
  v_vendor    vendors%rowtype;
  v_settings  settings%rowtype;
  v_zone      text;
  v_label     text;
  v_date      text;
  v_address   text[];
  v_details   text[][] := '{}';  -- {label, value}
  v_line      record;
  v_total     numeric := 0;
  v_any_cost  boolean := false;
  v_rows_html text := '';
  v_text      text[] := '{}';
  v_html      text;
  i           integer;
begin
  select * into v_po from purchase_orders where id = p_po_id;
  if not found then
    raise exception 'Purchase order not found' using errcode = 'P0002';
  end if;
  select * into v_vendor from vendors where id = v_po.vendor_id;
  select * into v_settings from settings where id;
  v_zone := coalesce(v_settings.time_zone, 'UTC');
  v_label := 'PO-' || v_po.number;
  v_date := to_char(coalesce(v_po.sent_at, now()) at time zone v_zone, 'Mon FMDD, YYYY');

  select coalesce(array_agg(btrim(l) order by n), '{}') into v_address
    from unnest(string_to_array(coalesce(v_settings.shop_address, ''), E'\n')) with ordinality as a(l, n)
   where btrim(l) <> '';

  v_details := array[array['Vendor', v_vendor.name]];
  if v_vendor.contact_name is not null then
    v_details := v_details || array[array['Attention', v_vendor.contact_name]];
  end if;
  if v_vendor.account_number is not null then
    v_details := v_details || array[array['Our account', v_vendor.account_number]];
  end if;
  if v_vendor.terms is not null then
    v_details := v_details || array[array['Terms', v_vendor.terms]];
  end if;

  -- Header (text).
  v_text := v_text
    || coalesce(nullif(btrim(v_settings.shop_name), ''), 'Purchase order')
    || v_address
    || ''::text
    || ('Purchase order ' || v_label)
    || v_date;
  for i in 1 .. array_length(v_details, 1) loop
    v_text := v_text || (v_details[i][1] || ': ' || v_details[i][2]);
  end loop;
  v_text := v_text || ''::text;

  for v_line in
    select l.*, trim(coalesce(p.brand || ' ', '') || p.name) as product
      from po_lines l
      join products p on p.id = l.product_id
     where l.purchase_order_id = p_po_id
     order by l.line_no
  loop
    if v_line.unit_cost is not null then
      v_any_cost := true;
      v_total := v_total + v_line.qty_ordered * v_line.unit_cost;
    end if;
    v_rows_html := v_rows_html || format(
      E'<tr style="border-bottom:1px solid #ddd;"><td style="padding:4px 8px 4px 0;font-family:monospace;">%s</td>'
      || '<td style="padding:4px 8px 4px 0;">%s</td><td style="padding:4px 0;text-align:right;">%s</td>'
      || '<td style="padding:4px 0 4px 8px;text-align:right;">%s</td><td style="padding:4px 0 4px 8px;text-align:right;">%s</td></tr>\n',
      coalesce(html_escape(v_line.vendor_sku), ''),
      html_escape(v_line.product),
      trim_scale(v_line.qty_ordered),
      coalesce(receipt_dollars(v_line.unit_cost), ''),
      coalesce(receipt_dollars(v_line.qty_ordered * v_line.unit_cost), ''));
    v_text := v_text || (
      trim_scale(v_line.qty_ordered) || ' × ' || v_line.product
      || coalesce(' (' || v_line.vendor_sku || ')', '')
      || coalesce(' @ ' || receipt_dollars(v_line.unit_cost), ''));
  end loop;

  if v_any_cost then
    v_text := v_text || ''::text || ('Total: ' || receipt_dollars(v_total));
  end if;
  if v_po.note is not null then
    v_text := v_text || ''::text || ('Note: ' || v_po.note);
  end if;

  v_html := format(
    E'<!doctype html>\n'
    || E'<html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>Purchase order %s</title></head>\n'
    || E'<body style="margin:0;padding:16px;background:#ffffff;color:#000000;font-family:Helvetica,Arial,sans-serif;font-size:14px;">\n'
    || E'<div style="max-width:720px;margin:0 auto;">\n'
    || E'<table role="presentation" style="width:100%%;border-collapse:collapse;margin-bottom:20px;"><tr>\n'
    || E'<td style="vertical-align:top;">%s%s</td>\n'
    || E'<td style="vertical-align:top;text-align:right;"><div style="font-size:18px;font-weight:bold;">Purchase order %s</div><div>%s</div></td>\n'
    || E'</tr></table>\n'
    || E'<table role="presentation" style="border-collapse:collapse;margin-bottom:16px;">%s</table>\n'
    || E'<table style="width:100%%;border-collapse:collapse;">\n'
    || E'<thead><tr style="border-bottom:1px solid #000;text-align:left;">'
    || '<th style="padding:4px 8px 4px 0;">Vendor SKU</th><th style="padding:4px 8px 4px 0;">Item</th>'
    || '<th style="padding:4px 0;text-align:right;">Qty</th><th style="padding:4px 0 4px 8px;text-align:right;">Unit cost</th>'
    || E'<th style="padding:4px 0 4px 8px;text-align:right;">Total</th></tr></thead>\n'
    || E'<tbody>\n%s</tbody></table>\n%s%s</div>\n</body></html>',
    html_escape(v_label),
    coalesce('<h1 style="font-size:22px;margin:0 0 4px;">' || html_escape(nullif(btrim(v_settings.shop_name), '')) || '</h1>', ''),
    (select coalesce(string_agg('<div>' || html_escape(l) || '</div>', '' order by n), '')
       from unnest(v_address) with ordinality as a(l, n)),
    html_escape(v_label),
    html_escape(v_date),
    (select string_agg('<tr><td style="padding:2px 12px 2px 0;color:#555;">' || html_escape(v_details[n][1])
                       || '</td><td style="padding:2px 0;font-weight:bold;">' || html_escape(v_details[n][2]) || '</td></tr>', ''
                       order by n)
       from generate_series(1, array_length(v_details, 1)) as n),
    v_rows_html,
    case when v_any_cost then
      '<p style="text-align:right;font-weight:bold;margin:12px 0 0;">Total ' || receipt_dollars(v_total) || E'</p>\n'
    else '' end,
    coalesce('<p style="white-space:pre-line;border-top:1px solid #000;margin-top:16px;padding-top:8px;">'
             || html_escape(v_po.note) || E'</p>\n', ''));

  return jsonb_build_object('text', array_to_string(v_text, E'\n'), 'html', v_html);
end;
$$;
revoke all on function purchase_order_email_content(uuid) from public, anon, authenticated;
