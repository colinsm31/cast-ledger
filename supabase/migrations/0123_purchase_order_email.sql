-- =============================================================================
-- 0123_purchase_order_email.sql — emailing a purchase order to its vendor
-- (AceStock, Phase 4C)
--
-- Adds:
--   1. notifications.kind 'purchase_order' and notifications.purchase_order_id,
--      so an emailed order goes through the same queue, log and sender as
--      receipts (the send-notifications function sends any queued email).
--   2. purchase_order_email_content(order) — the order as an email, in HTML and
--      plain text: shop name and address, PO number and date, vendor, the
--      shop's account number and terms, each line (vendor SKU, product, qty,
--      unit cost, total), the order total and its note. Same layout as the
--      printed order.
--   3. queue_purchase_order_email(order, to) — admins: queue the email to the
--      vendor (or another address) and mark a draft sent. A draft or sent
--      order can be emailed; at most 5 times an hour per order.
--
-- Re-runnable.
-- =============================================================================

-- 1. The queue takes purchase orders ------------------------------------------------
alter table notifications drop constraint if exists notifications_kind_check;
alter table notifications add constraint notifications_kind_check
  check (kind in ('job_ready', 'receipt', 'purchase_order'));
alter table notifications add column if not exists purchase_order_id uuid references purchase_orders (id) on delete set null;
create index if not exists notifications_purchase_order_idx on notifications (purchase_order_id, created_at desc)
  where purchase_order_id is not null;
comment on column notifications.purchase_order_id is 'The purchase order this email sent to a vendor (0123)';

-- 2. The order as an email -------------------------------------------------------------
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

-- 3. queue_purchase_order_email ------------------------------------------------------
create or replace function queue_purchase_order_email(p_po_id uuid, p_to text)
returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_to       text := btrim(coalesce(p_to, ''));
  v_po       purchase_orders%rowtype;
  v_shop     text;
  v_recent   integer;
  v_content  jsonb;
  v_id       uuid;
begin
  perform require_purchasing_admin();
  if not is_valid_email(v_to) then
    raise exception 'Enter a valid email address for the vendor' using errcode = '22023';
  end if;
  select * into v_po from purchase_orders where id = p_po_id for update;
  if not found then
    raise exception 'Purchase order not found' using errcode = 'P0002';
  end if;
  if v_po.status not in ('draft', 'sent') then
    raise exception 'PO-% is %; it can''t be emailed', v_po.number, v_po.status using errcode = '22023';
  end if;
  select count(*) into v_recent
    from notifications
   where purchase_order_id = p_po_id and created_at > now() - interval '1 hour';
  if v_recent >= 5 then
    raise exception 'PO-% was already emailed 5 times in the last hour; try again later', v_po.number
      using errcode = '22023';
  end if;

  -- Emailing a draft sends it: mark it first, so the email shows the sent date.
  if v_po.status = 'draft' then
    update purchase_orders set status = 'sent', sent_at = now(), sent_by = auth.uid() where id = v_po.id;
  end if;

  select nullif(btrim(shop_name), '') into v_shop from settings where id;
  v_content := purchase_order_email_content(p_po_id);
  insert into notifications (kind, channel, purchase_order_id, to_address, subject, body, html)
  values ('purchase_order', 'email', p_po_id, v_to,
          format('Purchase order PO-%s%s', v_po.number, coalesce(' from ' || v_shop, '')),
          v_content ->> 'text', v_content ->> 'html')
  returning id into v_id;
  return v_id;
end;
$$;
revoke all on function queue_purchase_order_email(uuid, text) from public, anon;
grant execute on function queue_purchase_order_email(uuid, text) to authenticated;
