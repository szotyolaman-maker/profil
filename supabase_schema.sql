
create extension if not exists pgcrypto;
create table if not exists items (
  id uuid primary key default gen_random_uuid(),
  product text not null,
  lot text not null,
  po text not null,
  pallets_target integer not null default 1,
  status text not null default 'open' check (status in ('open','closed')),
  closed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create table if not exists machine_item_states (
  id uuid primary key default gen_random_uuid(),
  item_id uuid not null references items(id) on delete cascade,
  machine text not null check (machine in ('DF6 No. 1','DF6 No. 2')),
  current_pallet_number integer not null default 0,
  partial_boxes integer not null default 0,
  last_completed_pallet integer not null default 0,
  updated_at timestamptz not null default now(),
  unique(item_id, machine)
);
create table if not exists pallet_logs (
  id uuid primary key default gen_random_uuid(),
  item_id uuid not null references items(id) on delete cascade,
  machine text not null check (machine in ('DF6 No. 1','DF6 No. 2')),
  shift text not null,
  operator_name text,
  pallet_number integer not null,
  status text not null check (status in ('done','partial','deleted','corrected')),
  boxes integer not null default 0,
  note text,
  created_at timestamptz not null default now()
);
create table if not exists shift_logs (
  id uuid primary key default gen_random_uuid(),
  item_id uuid not null references items(id) on delete cascade,
  machine text not null check (machine in ('DF6 No. 1','DF6 No. 2')),
  shift text not null,
  operator_name text,
  pallets_produced integer not null default 0,
  total_boxes_produced integer not null default 0,
  note text,
  created_at timestamptz not null default now()
);
create table if not exists audit_events (
  id uuid primary key default gen_random_uuid(),
  item_id uuid references items(id) on delete cascade,
  machine text,
  event_type text not null,
  message text not null,
  created_at timestamptz not null default now()
);
alter publication supabase_realtime add table items;
alter publication supabase_realtime add table machine_item_states;
alter publication supabase_realtime add table pallet_logs;
alter publication supabase_realtime add table shift_logs;
alter publication supabase_realtime add table audit_events;
create or replace function touch_updated_at() returns trigger as $$ begin new.updated_at = now(); return new; end; $$ language plpgsql;
drop trigger if exists trg_items_updated_at on items;
create trigger trg_items_updated_at before update on items for each row execute function touch_updated_at();
drop trigger if exists trg_states_updated_at on machine_item_states;
create trigger trg_states_updated_at before update on machine_item_states for each row execute function touch_updated_at();
create or replace function ensure_machine_states(p_item_id uuid) returns void as $$
begin
  insert into machine_item_states (item_id, machine)
  values (p_item_id, 'DF6 No. 1'), (p_item_id, 'DF6 No. 2')
  on conflict (item_id, machine) do nothing;
end; $$ language plpgsql;
create or replace function allocate_or_resume_pallet(p_item_id uuid,p_machine text)
returns table (machine text,pallet_number integer,partial_boxes integer,last_completed_pallet integer) as $$
declare next_pallet integer; current_partial integer; current_last integer;
begin
  perform pg_advisory_xact_lock(hashtext(p_item_id::text));
  perform ensure_machine_states(p_item_id);
  select mis.current_pallet_number, mis.partial_boxes, mis.last_completed_pallet into next_pallet, current_partial, current_last
  from machine_item_states mis where mis.item_id = p_item_id and mis.machine = p_machine for update;
  if current_partial > 0 then return query select p_machine, next_pallet, current_partial, current_last; return; end if;
  select greatest(coalesce((select max(current_pallet_number) from machine_item_states where item_id = p_item_id),0),coalesce((select max(last_completed_pallet) from machine_item_states where item_id = p_item_id),0)) + 1 into next_pallet;
  update machine_item_states set current_pallet_number = next_pallet, partial_boxes = 0 where item_id = p_item_id and machine = p_machine;
  return query select p_machine, next_pallet, 0, current_last;
end; $$ language plpgsql;
create or replace function apply_shift_entry(p_item_id uuid,p_machine text,p_shift text,p_operator_name text,p_boxes integer,p_boxes_per_pallet integer)
returns table (pallet_number integer,partial_boxes integer,last_completed_pallet integer,pallets_produced integer,total_boxes_produced integer,note text) as $$
declare s machine_item_states%rowtype; produced_pallets integer := 0; produced_boxes integer := p_boxes; note_text text;
begin
  perform pg_advisory_xact_lock(hashtext(p_item_id::text));
  perform ensure_machine_states(p_item_id);
  select * into s from machine_item_states where item_id = p_item_id and machine = p_machine for update;
  if s.current_pallet_number = 0 then perform allocate_or_resume_pallet(p_item_id, p_machine); select * into s from machine_item_states where item_id = p_item_id and machine = p_machine for update; end if;
  if p_boxes < 0 then raise exception 'Negatív dobozszám nem adható meg'; end if;
  if s.partial_boxes + p_boxes > p_boxes_per_pallet then raise exception 'Túl sok doboz kerülne a raklapra'; end if;
  if s.partial_boxes + p_boxes = p_boxes_per_pallet then
    update machine_item_states set last_completed_pallet = s.current_pallet_number, current_pallet_number = 0, partial_boxes = 0 where id = s.id;
    insert into pallet_logs(item_id, machine, shift, operator_name, pallet_number, status, boxes, note) values (p_item_id, p_machine, p_shift, p_operator_name, s.current_pallet_number, 'done', p_boxes_per_pallet, 'Raklap készre zárva');
    produced_pallets := 1; note_text := 'Raklap készre zárva';
    return query select s.current_pallet_number, 0, s.current_pallet_number, produced_pallets, produced_boxes, note_text; return;
  else
    update machine_item_states set partial_boxes = s.partial_boxes + p_boxes where id = s.id;
    insert into pallet_logs(item_id, machine, shift, operator_name, pallet_number, status, boxes, note) values (p_item_id, p_machine, p_shift, p_operator_name, s.current_pallet_number, 'partial', s.partial_boxes + p_boxes, 'Félkész raklap mentve');
    note_text := 'Félkész raklap mentve';
    return query select s.current_pallet_number, s.partial_boxes + p_boxes, s.last_completed_pallet, produced_pallets, produced_boxes, note_text; return;
  end if;
end; $$ language plpgsql;
