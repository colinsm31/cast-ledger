-- =============================================================================
-- 0137_customer_groups.sql — coach, team and club accounts (AceStock, Phase 6B)
--
-- Adds:
--   1. customer_groups — a coach's players, a team or a club: its name, kind
--      (coach / team / club), the coach or contact (a customer), its pricing
--      (a percent off products and a stringing labour price, both optional;
--      0138 applies them at the register), whether it's active, and notes.
--   2. customer_group_members — which customers are in which group, who added
--      them and when. A customer can be in several groups (0138: the best
--      price wins).
--
-- Everyone signed in reads both; only admins add, change or remove (a group
-- gives standing discounts). A group used by a sale can't be deleted
-- (0138's sale_lines.customer_group_id), so it's made inactive instead.
-- Re-runnable.
-- =============================================================================

create table if not exists customer_groups (
  id                       uuid primary key default gen_random_uuid(),
  name                     text not null,
  kind                     text not null check (kind in ('coach', 'team', 'club')),
  contact_customer_id      uuid references customers (id) on delete set null,
  product_discount_percent numeric not null default 0,
  stringing_labor_price    numeric,
  is_active                boolean not null default true,
  notes                    text,
  created_by               uuid references profiles (id) default auth.uid(),
  created_at               timestamptz not null default now(),
  updated_at               timestamptz not null default now(),
  constraint ck_customer_groups_name check (name = btrim(name) and char_length(name) between 1 and 80),
  constraint ck_customer_groups_discount check (
    product_discount_percent between 0 and 100 and product_discount_percent <> 'NaN'
    and product_discount_percent = round(product_discount_percent, 2)),
  constraint ck_customer_groups_labor check (
    stringing_labor_price is null
    or (stringing_labor_price >= 0 and stringing_labor_price <> 'NaN'
        and stringing_labor_price = round(stringing_labor_price, 2))),
  constraint ck_customer_groups_notes check (notes is null or char_length(notes) <= 500)
);
create unique index if not exists customer_groups_name_key on customer_groups (lower(name));
comment on table customer_groups is
  'Coach, team and club accounts, with group pricing applied at the register (0138)';
comment on column customer_groups.product_discount_percent is 'Percent off products for members (0 = none)';
comment on column customer_groups.stringing_labor_price    is 'Stringing labour price for members; null = the shop''s usual price';

create table if not exists customer_group_members (
  group_id     uuid not null references customer_groups (id) on delete cascade,
  customer_id  uuid not null references customers (id) on delete cascade,
  added_by     uuid references profiles (id) default auth.uid(),
  added_at     timestamptz not null default now(),
  primary key (group_id, customer_id)
);
create index if not exists customer_group_members_customer_idx on customer_group_members (customer_id);
comment on table customer_group_members is 'Which customers are in which coach, team or club group';

drop trigger if exists trg_customer_groups_updated_at on customer_groups;
create trigger trg_customer_groups_updated_at before update on customer_groups
  for each row execute function set_updated_at();

-- Access: staff read; admins write.
alter table customer_groups enable row level security;
alter table customer_group_members enable row level security;

drop policy if exists customer_groups_staff_read on customer_groups;
create policy customer_groups_staff_read on customer_groups for select to authenticated using (is_staff());
drop policy if exists customer_groups_admin_insert on customer_groups;
create policy customer_groups_admin_insert on customer_groups for insert to authenticated with check (is_admin());
drop policy if exists customer_groups_admin_update on customer_groups;
create policy customer_groups_admin_update on customer_groups for update to authenticated using (is_admin()) with check (is_admin());
drop policy if exists customer_groups_admin_delete on customer_groups;
create policy customer_groups_admin_delete on customer_groups for delete to authenticated using (is_admin());

drop policy if exists customer_group_members_staff_read on customer_group_members;
create policy customer_group_members_staff_read on customer_group_members for select to authenticated using (is_staff());
drop policy if exists customer_group_members_admin_insert on customer_group_members;
create policy customer_group_members_admin_insert on customer_group_members for insert to authenticated with check (is_admin());
drop policy if exists customer_group_members_admin_delete on customer_group_members;
create policy customer_group_members_admin_delete on customer_group_members for delete to authenticated using (is_admin());

revoke all on customer_groups, customer_group_members from anon, authenticated;
grant select, delete on customer_groups to authenticated;
grant insert (id, name, kind, contact_customer_id, product_discount_percent, stringing_labor_price, is_active, notes)
  on customer_groups to authenticated;
grant update (name, kind, contact_customer_id, product_discount_percent, stringing_labor_price, is_active, notes)
  on customer_groups to authenticated;
grant select, delete on customer_group_members to authenticated;
grant insert (group_id, customer_id) on customer_group_members to authenticated;

drop trigger if exists trg_enforce_staff_writer on customer_groups;
create trigger trg_enforce_staff_writer before insert or update or delete on customer_groups
  for each statement execute function enforce_staff_writer();
drop trigger if exists trg_enforce_staff_writer on customer_group_members;
create trigger trg_enforce_staff_writer before insert or update or delete on customer_group_members
  for each statement execute function enforce_staff_writer();
