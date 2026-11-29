-- =============================================================================
-- 0119_vendors.sql — the shop's vendors, and each product's default vendor
-- (AceStock, Phase 4C)
--
-- Adds:
--   1. vendors — who the shop buys from: contact, email, phone, address, the
--      shop's account number with them, payment terms and notes. Everyone
--      signed in reads them; admins add and edit them. Vendors aren't deleted
--      (purchase orders will point at them); an admin marks one inactive.
--   2. products.vendor_id / products.vendor_sku — the vendor a product is
--      usually ordered from, and that vendor's code for it. Staff who edit
--      products set them, like the rest of the product.
--
-- Re-runnable.
-- =============================================================================

-- 1. Vendors -----------------------------------------------------------------
create table if not exists vendors (
  id              uuid primary key default gen_random_uuid(),
  name            text not null check (char_length(btrim(name)) between 1 and 100),
  contact_name    text check (char_length(contact_name) <= 100),
  email           text check (email is null or is_valid_email(email)),
  phone           text check (char_length(phone) <= 40),
  address         text check (char_length(address) <= 500),
  account_number  text check (char_length(account_number) <= 60),
  terms           text check (char_length(terms) <= 100),
  notes           text check (char_length(notes) <= 2000),
  is_active       boolean not null default true,
  created_by      uuid default auth.uid() references profiles (id),
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now()
);
comment on table vendors is 'Who the shop buys from: contact, account number, terms (0119)';
comment on column vendors.terms is 'Payment terms as the vendor states them, e.g. Net 30';
create unique index if not exists uq_vendors_name on vendors (lower(btrim(name)));

drop trigger if exists trg_vendors_updated_at on vendors;
create trigger trg_vendors_updated_at before update on vendors
  for each row execute function set_updated_at();

alter table vendors enable row level security;
drop policy if exists vendors_staff_select on vendors;
drop policy if exists vendors_admin_insert on vendors;
drop policy if exists vendors_admin_update on vendors;
create policy vendors_staff_select on vendors for select to authenticated using (is_staff());
create policy vendors_admin_insert on vendors for insert to authenticated with check (is_admin());
create policy vendors_admin_update on vendors for update to authenticated using (is_admin()) with check (is_admin());
revoke all on vendors from anon, authenticated;
grant select on vendors to authenticated;
grant insert (id, name, contact_name, email, phone, address, account_number, terms, notes, is_active)
  on vendors to authenticated;
grant update (name, contact_name, email, phone, address, account_number, terms, notes, is_active)
  on vendors to authenticated;

drop trigger if exists trg_enforce_staff_writer on vendors;
create trigger trg_enforce_staff_writer before insert or update or delete on vendors
  for each statement execute function enforce_staff_writer();

-- 2. Each product's default vendor and vendor SKU -----------------------------
alter table products add column if not exists vendor_id uuid references vendors (id);
alter table products add column if not exists vendor_sku text;
alter table products drop constraint if exists ck_products_vendor_sku;
alter table products add constraint ck_products_vendor_sku
  check (vendor_sku is null or char_length(btrim(vendor_sku)) between 1 and 60);
comment on column products.vendor_id is 'The vendor this product is usually ordered from (0119)';
comment on column products.vendor_sku is 'The default vendor''s own code for this product (0119)';
create index if not exists idx_products_vendor on products (vendor_id) where vendor_id is not null;
