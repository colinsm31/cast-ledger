-- =============================================================================
-- 0140_shop_setup.sql — the guided setup checklist (AceStock, Phase 6E)
--
-- Adds:
--   1. settings.setup_finished_at — when an admin marked the shop's setup
--      finished (the Home page stops offering the checklist); null = not yet.
--   2. settings.setup_skipped_steps — steps an admin said don't apply (for
--      example a shop with no sales tax, or one person running it alone).
--   3. shop_setup_status() — one row per setup step, in order, saying whether
--      it's done, worked out from the shop's real data rather than ticked by
--      hand: shop details, tax, stringing price, categories, staff, cash
--      drawers and products.
--
-- Both columns are written like any other setting (admins only, through the
-- settings row's existing policy). shop_setup_status() runs with the caller's
-- rights and answers admins only. Re-runnable, also after 0141 renamed the
-- column and changed the function's answer (run 0141 again after it).
-- =============================================================================

alter table settings add column if not exists setup_finished_at timestamptz;
comment on column settings.setup_finished_at is 'When an admin finished the setup checklist (6E); null = still offered on Home';

do $$
begin
  -- 0141 renames this column to setup_checked_steps; don't add it back.
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'settings'
                    and column_name = 'setup_checked_steps') then
    alter table settings add column if not exists setup_skipped_steps text[] not null default '{}';
    alter table settings drop constraint if exists ck_settings_setup_skipped_steps;
    alter table settings add constraint ck_settings_setup_skipped_steps check (
      setup_skipped_steps <@ array['shop', 'tax', 'stringing', 'categories', 'staff', 'drawers', 'products']::text[]);
    comment on column settings.setup_skipped_steps is 'Setup steps an admin marked as not needed (6E)';
  end if;
end;
$$;

-- Its answer changes in 0141, so it's dropped rather than replaced.
drop function if exists shop_setup_status();

create function shop_setup_status()
returns table (step text, done boolean, skipped boolean)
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
      (4, 'categories', exists (select 1 from categories)),
      (5, 'staff',      (select count(*) from profiles where role in ('staff', 'admin')) > 1),
      (6, 'drawers',    exists (select 1 from drawers where is_active)),
      (7, 'products',   exists (select 1 from products))
  )
  select s.step, s.done, s.step = any (v_settings.setup_skipped_steps)
    from steps s
   order by s.sort_order;
end;
$$;

comment on function shop_setup_status() is
  'The setup checklist (6E): each step and whether it''s done or skipped. Admins only.';

revoke all on function shop_setup_status() from public, anon;
grant execute on function shop_setup_status() to authenticated;
