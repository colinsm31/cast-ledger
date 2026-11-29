-- =============================================================================
-- 0130_product_price_history.sql — who changed a product's price or cost, and
-- when (AceStock, Phase 4C review)
--
-- Any staff member can now change a product's selling price and cost, on the
-- product or right in the products list (4C review), and receiving changes the
-- cost too. The user asked for a record of those changes.
--
--   1. product_price_changes: one row per change of a product's sell_price or
--      cost: the old and new amounts, who, when, and how (an edit, or a delivery
--      received against a purchase order).
--   2. A trigger on products writes it, so every way of changing a price or
--      cost is recorded (product form, quick edit, receiving). Receiving marks
--      its changes with the acestock.cost_source setting (0129).
--
-- Everyone signed in reads the history; nobody writes it directly. Re-runnable.
-- =============================================================================

-- 1. The history ------------------------------------------------------------------------
create table if not exists product_price_changes (
  id          uuid primary key default gen_random_uuid(),
  product_id  uuid not null references products (id) on delete cascade,
  field       text not null check (field in ('sell_price', 'cost')),
  old_value   numeric(12, 2),
  new_value   numeric(12, 2),
  source      text not null default 'edit' check (source in ('edit', 'receiving')),
  changed_by  uuid default auth.uid() references profiles (id),
  changed_at  timestamptz not null default now()
);
comment on table product_price_changes is 'Each change of a product''s selling price or cost: old, new, who, when, how (0130)';
create index if not exists idx_product_price_changes_product on product_price_changes (product_id, changed_at desc);
create index if not exists idx_product_price_changes_when on product_price_changes (changed_at desc);

alter table product_price_changes enable row level security;
drop policy if exists product_price_changes_staff_select on product_price_changes;
create policy product_price_changes_staff_select on product_price_changes for select to authenticated using (is_staff());
revoke all on product_price_changes from anon, authenticated;
grant select on product_price_changes to authenticated;

drop trigger if exists trg_enforce_staff_writer on product_price_changes;
create trigger trg_enforce_staff_writer before insert or update or delete on product_price_changes
  for each statement execute function enforce_staff_writer();

-- 2. Recording each change ------------------------------------------------------------------
-- Owner's rights, so the row is written whoever changed the product; it runs
-- only as a trigger (nobody signed in can call it).
create or replace function log_product_price_change()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_source text := case when current_setting('acestock.cost_source', true) = 'receiving' then 'receiving' else 'edit' end;
begin
  if new.sell_price is distinct from old.sell_price then
    insert into product_price_changes (product_id, field, old_value, new_value, source)
    values (new.id, 'sell_price', old.sell_price, new.sell_price, v_source);
  end if;
  if new.cost is distinct from old.cost then
    insert into product_price_changes (product_id, field, old_value, new_value, source)
    values (new.id, 'cost', old.cost, new.cost, v_source);
  end if;
  return null;
end;
$$;
revoke all on function log_product_price_change() from public, anon, authenticated;

drop trigger if exists trg_products_price_history on products;
create trigger trg_products_price_history after update of sell_price, cost on products
  for each row execute function log_product_price_change();
