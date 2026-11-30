-- =============================================================================
-- 0136_player_profiles.sql — a player profile on each customer (AceStock, Phase 6B)
--
-- Before:
--   • Drop-off offered the racquet's and the customer's last setups (3A); the
--     customer's preferred setup wasn't kept anywhere.
--
-- Now, on customers (one profile per customer, so columns, not a table):
--   1. preferred_main_product_id / preferred_main_tension and the same for
--      crosses: the setup the player asks for. Strings must be catalog
--      strings when chosen; a tension can be kept on its own.
--   2. play_level: from the shop's own list (lookup kind 'play_level', seeded
--      with the usual ratings and editable like the other lists).
--   3. player_notes: anything else the stringer should know.
-- Team, club and coach come from group memberships (0137), not typed here.
--
-- Staff read and change them like the rest of the customer record.
-- Re-runnable.
-- =============================================================================

alter table customers add column if not exists preferred_main_product_id  uuid references products (id) on delete set null;
alter table customers add column if not exists preferred_main_tension     numeric(4, 1);
alter table customers add column if not exists preferred_cross_product_id uuid references products (id) on delete set null;
alter table customers add column if not exists preferred_cross_tension    numeric(4, 1);
alter table customers add column if not exists play_level                 text;
alter table customers add column if not exists player_notes               text;

alter table customers drop constraint if exists ck_customers_player_profile;
alter table customers add constraint ck_customers_player_profile check (
  (preferred_main_tension is null or (preferred_main_tension between 10 and 90 and preferred_main_tension <> 'NaN'))
  and (preferred_cross_tension is null or (preferred_cross_tension between 10 and 90 and preferred_cross_tension <> 'NaN'))
  and (play_level is null or char_length(btrim(play_level)) between 1 and 40)
  and (player_notes is null or char_length(player_notes) <= 500)
);

comment on column customers.preferred_main_product_id  is 'Player profile: the mains string the player prefers (a catalog string)';
comment on column customers.preferred_main_tension     is 'Player profile: preferred mains tension (lbs)';
comment on column customers.preferred_cross_product_id is 'Player profile: the crosses string the player prefers (a catalog string)';
comment on column customers.preferred_cross_tension    is 'Player profile: preferred crosses tension (lbs)';
comment on column customers.play_level                 is 'Player profile: level, from lookup kind play_level (e.g. 3.5)';
comment on column customers.player_notes               is 'Player profile: notes for the stringer';

create index if not exists customers_preferred_main_idx  on customers (preferred_main_product_id)  where preferred_main_product_id is not null;
create index if not exists customers_preferred_cross_idx on customers (preferred_cross_product_id) where preferred_cross_product_id is not null;

grant update (preferred_main_product_id, preferred_main_tension, preferred_cross_product_id,
              preferred_cross_tension, play_level, player_notes) on customers to authenticated;

-- A preferred string must be a catalog string when it's chosen or changed (a
-- string made inactive later stays on the profile, shown as it is).
create or replace function guard_player_profile()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
declare
  v_side    text;
  v_product uuid;
  v_old     uuid;
  v_label   text;
  v_string  boolean;
  v_active  boolean;
begin
  foreach v_side in array array['mains', 'crosses'] loop
    if v_side = 'mains' then
      v_product := new.preferred_main_product_id;
      v_old := case when tg_op = 'UPDATE' then old.preferred_main_product_id end;
    else
      v_product := new.preferred_cross_product_id;
      v_old := case when tg_op = 'UPDATE' then old.preferred_cross_product_id end;
    end if;
    if v_product is not null and v_product is distinct from v_old then
      select trim(coalesce(p.brand || ' ', '') || p.name), c.name = 'Strings', p.is_active
        into v_label, v_string, v_active
        from products p left join categories c on c.id = p.category_id
       where p.id = v_product;
      if not coalesce(v_string, false) then
        raise exception 'The preferred % (%) isn''t a string', v_side, coalesce(v_label, 'unknown product');
      end if;
      if not v_active then
        raise exception '% is no longer active, so it can''t be a preferred string', v_label;
      end if;
    end if;
  end loop;
  new.play_level := nullif(btrim(new.play_level), '');
  new.player_notes := nullif(btrim(new.player_notes), '');
  return new;
end;
$$;

drop trigger if exists trg_guard_player_profile on customers;
create trigger trg_guard_player_profile
  before insert or update of preferred_main_product_id, preferred_cross_product_id, play_level, player_notes
  on customers for each row execute function guard_player_profile();

-- The usual ratings, so the list isn't empty on day one.
insert into lookup_values (kind, value)
select 'play_level', v
  from unnest(array['Beginner', '2.5', '3.0', '3.5', '4.0', '4.5', '5.0+', 'Junior']) v
on conflict (kind, value) do nothing;
