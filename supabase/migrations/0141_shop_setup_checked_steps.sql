-- =============================================================================
-- 0141_shop_setup_checked_steps.sql — steps ticked off by hand (AceStock, 6E)
--
-- 0140 let an admin "skip" a setup step that doesn't apply. Categories need
-- the same tick for a different reason: every shop starts with the starter
-- tennis categories (0008/0011), so "has a category" is always true and says
-- nothing. The step is really "review the categories", which only a person can
-- say is done. So:
--   1. settings.setup_skipped_steps is renamed setup_checked_steps: steps an
--      admin ticked off by hand (reviewed, or not needed here).
--   2. shop_setup_status() returns `checked` instead of `skipped`, and the
--      categories step is only done once it's ticked.
-- Re-runnable.
-- =============================================================================

do $$
begin
  if exists (select 1 from information_schema.columns
              where table_schema = 'public' and table_name = 'settings'
                and column_name = 'setup_skipped_steps') then
    alter table settings rename column setup_skipped_steps to setup_checked_steps;
  end if;
end;
$$;

alter table settings drop constraint if exists ck_settings_setup_skipped_steps;
alter table settings drop constraint if exists ck_settings_setup_checked_steps;
alter table settings add constraint ck_settings_setup_checked_steps check (
  setup_checked_steps <@ array['shop', 'tax', 'stringing', 'categories', 'staff', 'drawers', 'products']::text[]);

comment on column settings.setup_checked_steps is
  'Setup steps an admin ticked off by hand: reviewed, or not needed in this shop (6E)';

-- The return type changes (skipped -> checked), so drop and re-create.
drop function if exists shop_setup_status();

create function shop_setup_status()
returns table (step text, done boolean, checked boolean)
language plpgsql
stable
security invoker
set search_path = public, pg_temp
as $$
declare
  v_settings settings%rowtype;
begin
  if not is_admin() then
    raise exception 'Only admins can see the shop setup checklist';
  end if;
  select * into v_settings from settings where id;

  return query
  with steps (sort_order, step, done) as (
    values
      (1, 'shop',
          nullif(btrim(v_settings.shop_name), '') is not null
          and v_settings.time_zone is not null),
      (2, 'tax',        coalesce(v_settings.tax_rate, 0) > 0),
      (3, 'stringing',  coalesce(v_settings.stringing_labor, 0) > 0),
      -- Every shop starts with categories, so only a person can say they're right.
      (4, 'categories', false),
      (5, 'staff',      (select count(*) from profiles where role in ('staff', 'admin')) > 1),
      (6, 'drawers',    exists (select 1 from drawers where is_active)),
      (7, 'products',   exists (select 1 from products))
  )
  select s.step, s.done, s.step = any (v_settings.setup_checked_steps)
    from steps s
   order by s.sort_order;
end;
$$;

comment on function shop_setup_status() is
  'The setup checklist (6E): each step, whether the shop''s data shows it done, and whether an admin ticked it off. Admins only.';

revoke all on function shop_setup_status() from public, anon;
grant execute on function shop_setup_status() to authenticated;
