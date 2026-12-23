-- =====================================================================
-- 01_migration/02_migrate_inventory.sql
-- Migrates the legacy export into device -> slot -> card -> port.
--
-- What it shows:
--   * cleansing with a mapping table (vendors, statuses, port types)
--   * parsing slot paths in three formats (2/1, 2.1, 2-1)
--   * de-duplication: newest extract wins
--   * loading a hierarchy in the right order, including nested cards
--   * DML error logging: bad rows go to ERR$_ tables, the load continues
--   * a fixed rule for duplicate serial numbers: the first card by hostname and
--     slot is loaded, later ones are rejected (top-level cards before modules)
-- Run after 01_legacy_export.sql. Re-runnable: removes the previous run first.
-- =====================================================================
set serveroutput on

-- ---------------------------------------------------------------------
-- Error log tables (created once; Oracle's DBMS_ERRLOG names them ERR$_<table>)
-- ---------------------------------------------------------------------
declare
  procedure create_log (p_table varchar2) is
    v_count pls_integer;
  begin
    select count(*) into v_count from user_tables where table_name = 'ERR$_' || p_table;
    if v_count = 0 then
      dbms_errlog.create_error_log(dml_table_name => p_table);
    end if;
  end;
begin
  create_log('DEVICE');
  create_log('SLOT');
  create_log('CARD');
  create_log('PORT');
end;
/

-- ---------------------------------------------------------------------
-- Clean views over the staging tables
--   card_path: '2.1' and '2-1' become '2/1'
--   top_slot / sub_slot (cards only): the numbers in the path
--   rn = 1: the newest row for each card position or port
-- ---------------------------------------------------------------------
create or replace view v_legacy_card as
select x.*,
       row_number() over (partition by x.host_norm, x.card_path
                          order by x.extracted_at desc) as rn
from (
  select c.*,
         lower(trim(c.hostname))                               as host_norm,
         regexp_replace(trim(c.slot_path), '[.-]', '/')        as card_path,
         to_number(regexp_substr(c.slot_path, '\d+', 1, 1))    as top_slot,
         to_number(regexp_substr(c.slot_path, '\d+', 1, 2))    as sub_slot
  from   legacy_card_stg c
) x;

create or replace view v_legacy_port as
select x.*,
       row_number() over (partition by x.host_norm, x.card_path, x.port_no
                          order by x.extracted_at desc) as rn
from (
  select p.*,
         lower(trim(p.hostname))                               as host_norm,
         regexp_replace(trim(p.slot_path), '[.-]', '/')        as card_path,
         to_number(regexp_substr(p.port_number, '\d+'))        as port_no
  from   legacy_port_stg p
) x;

-- ---------------------------------------------------------------------
-- Every card with its hostname and path, decommissioned cards included
--   '5'   = the card in slot 5 of the device
--   '1/0' = the module in sub-slot 0 of the card in slot 1
-- (one level of nesting, like the export; 04_hierarchical_queries handles any depth)
-- ---------------------------------------------------------------------
create or replace view v_card_all as
-- cards that sit directly in a device
select c.card_id,
       d.hostname,
       to_char(s.slot_number)     as card_path,
       c.status                   as card_status,
       cast(null as varchar2(20)) as parent_status
from   card c
join   slot s   on s.slot_id   = c.slot_id
join   device d on d.device_id = s.device_id
union all
-- modules in a sub-slot of another card
select c.card_id,
       d.hostname,
       ps.slot_number || '/' || s.slot_number,
       c.status,
       pc.status
from   card c
join   slot s   on s.slot_id   = c.slot_id
join   card pc  on pc.card_id  = s.parent_card_id
join   slot ps  on ps.slot_id  = pc.slot_id
join   device d on d.device_id = ps.device_id;

-- ---------------------------------------------------------------------
-- Address book for cards: only the cards in place now,
-- so an address always means one card
-- ---------------------------------------------------------------------
create or replace view v_card_location as
select card_id, hostname, card_path
from   v_card_all
where  card_status <> 'Not Available'
and    (parent_status is null or parent_status <> 'Not Available');

-- ---------------------------------------------------------------------
-- Address book for ports: every port with its hostname, card path and a readable name.
-- The card's address comes from v_card_location.
-- port_name: type, slot, sub-slot if any, then port number, e.g. 10GE 1/0/2
--            (unique within a device, not across the network)
-- ---------------------------------------------------------------------
create or replace view v_port_location as
select p.port_id,
       cl.hostname,
       cl.card_path,
       p.port_type || ' ' || cl.card_path || '/' || p.port_number as port_name,
       p.port_number,
       p.port_type,
       p.status
from   port p
join   v_card_location cl on cl.card_id = p.card_id;

-- ---------------------------------------------------------------------
-- The migration procedure
-- ---------------------------------------------------------------------
create or replace procedure migrate_legacy_inventory as
  c_tag constant varchar2(30) := 'LEGACY_MIGRATION';

  procedure log_step (p_step varchar2) is
  begin
    dbms_output.put_line(rpad(p_step, 28) || sql%rowcount || ' rows');
  end;
begin
  -- 0. Remove a previous run, so the script can be re-run.
  --    Bottom up: a parent row cannot go while it still has children.
  --    v_card_all also finds decommissioned cards, which still hold their slot.
  delete from port where card_id in (
    select card_id from v_card_all
    where  hostname in (select host_norm from v_legacy_card));
  -- modules (their path has a '/')
  delete from card where card_id in (
    select card_id from v_card_all
    where  hostname in (select host_norm from v_legacy_card)
    and    card_path like '%/%');
  -- sub-slots
  delete from slot where parent_card_id in (
    select card_id from v_card_all
    where  hostname in (select host_norm from v_legacy_card));
  -- cards in device slots
  delete from card where card_id in (
    select card_id from v_card_all
    where  hostname in (select host_norm from v_legacy_card));
  delete from slot where device_id in (
    select device_id from device
    where  hostname in (select host_norm from v_legacy_card));
  delete from device where hostname in (select host_norm from v_legacy_card);
  delete from err$_device where ora_err_tag$ = c_tag;
  delete from err$_slot   where ora_err_tag$ = c_tag;
  delete from err$_card   where ora_err_tag$ = c_tag;
  delete from err$_port   where ora_err_tag$ = c_tag;

  -- 1. Devices: one per hostname; unmapped vendor or role -> NOT NULL error -> logged
  insert into device (hostname, device_role, vendor, model, site_code)
  select d.host_norm, mr.target_value, mv.target_value, d.device_model, d.site
  from  (select distinct host_norm, vendor, device_type, device_model,
                upper(trim(site)) as site
         from   v_legacy_card
         where  rn = 1) d
  left join dict_map_src_target_value mv on mv.domain = 'VENDOR'      and mv.source_value = upper(trim(d.vendor))
  left join dict_map_src_target_value mr on mr.domain = 'DEVICE_ROLE' and mr.source_value = upper(trim(d.device_type))
  log errors into err$_device (c_tag) reject limit unlimited;
  log_step('1. devices');

  -- 2. Top-level slots, for every slot that holds a card
  insert into slot (device_id, slot_number)
  select distinct d.device_id, l.top_slot
  from   v_legacy_card l
  join   device d on d.hostname = l.host_norm
  where  l.rn = 1
  log errors into err$_slot (c_tag) reject limit unlimited;
  log_step('2. top-level slots');

  -- 3. Top-level cards; a missing device (rejected in step 1) leaves slot_id NULL -> logged
  insert into card (slot_id, card_type, model, serial_number, status)
  select s.slot_id, l.card_type, l.card_model, trim(l.serial_number), ms.target_value
  from   v_legacy_card l
  left join device d     on d.hostname = l.host_norm
  left join slot s       on s.device_id = d.device_id and s.slot_number = l.top_slot
  left join dict_map_src_target_value ms on ms.domain = 'CARD_STATUS' and ms.source_value = upper(trim(l.card_status))
  where  l.rn = 1
  and    l.sub_slot is null
  order  by l.host_norm, l.top_slot   -- duplicate serial: the first position wins
  log errors into err$_card (c_tag) reject limit unlimited;
  log_step('3. top-level cards');

  -- 4. Sub-slots on parent cards, for every module in the export
  insert into slot (parent_card_id, slot_number)
  select distinct pc.card_id, l.sub_slot
  from   v_legacy_card l
  join   device d  on d.hostname = l.host_norm
  join   slot ts   on ts.device_id = d.device_id and ts.slot_number = l.top_slot
  join   card pc   on pc.slot_id = ts.slot_id
  where  l.rn = 1
  and    l.sub_slot is not null
  log errors into err$_slot (c_tag) reject limit unlimited;
  log_step('4. sub-slots');

  -- 5. Modules (cards in sub-slots)
  insert into card (slot_id, card_type, model, serial_number, status)
  select ss.slot_id, l.card_type, l.card_model, trim(l.serial_number), ms.target_value
  from   v_legacy_card l
  left join device d     on d.hostname = l.host_norm
  left join slot ts      on ts.device_id = d.device_id and ts.slot_number = l.top_slot
  left join card pc      on pc.slot_id = ts.slot_id
  left join slot ss      on ss.parent_card_id = pc.card_id and ss.slot_number = l.sub_slot
  left join dict_map_src_target_value ms on ms.domain = 'CARD_STATUS' and ms.source_value = upper(trim(l.card_status))
  where  l.rn = 1
  and    l.sub_slot is not null
  order  by l.host_norm, l.top_slot, l.sub_slot   -- same rule as in step 3
  log errors into err$_card (c_tag) reject limit unlimited;
  log_step('5. modules');

  -- 6. Ports: find the card by host + path; no card -> card_id NULL -> logged
  insert into port (card_id, port_number, port_type, status)
  select cl.card_id, p.port_no, mt.target_value, mst.target_value
  from   v_legacy_port p
  left join v_card_location cl on  cl.hostname  = p.host_norm
                               and cl.card_path = p.card_path
  left join dict_map_src_target_value mt  on mt.domain  = 'PORT_TYPE'   and mt.source_value  = upper(trim(p.port_type))
  left join dict_map_src_target_value mst on mst.domain = 'PORT_STATUS' and mst.source_value = upper(trim(p.port_status))
  where  p.rn = 1
  log errors into err$_port (c_tag) reject limit unlimited;
  log_step('6. ports');

  commit;
exception
  when others then
    rollback;
    raise;
end migrate_legacy_inventory;
/

-- ---------------------------------------------------------------------
-- Run it
-- ---------------------------------------------------------------------
exec migrate_legacy_inventory

-- Refresh optimizer statistics on the staging tables and the loaded tables,
-- because the load changed their row counts
begin
  for t in (select table_name from user_tables
            where table_name in ('LEGACY_CARD_STG', 'LEGACY_PORT_STG', 'DICT_MAP_SRC_TARGET_VALUE',
                                 'DEVICE', 'SLOT', 'CARD', 'PORT')) loop
    dbms_stats.gather_table_stats(user, t.table_name, no_invalidate => false);
  end loop;
end;
/

-- Rejected rows by table and reason
select 'device' as target, ora_err_mesg$ as error_message, count(*) as row_count
from   err$_device where ora_err_tag$ = 'LEGACY_MIGRATION' group by ora_err_mesg$
union all
select 'card', ora_err_mesg$, count(*)
from   err$_card   where ora_err_tag$ = 'LEGACY_MIGRATION' group by ora_err_mesg$
union all
select 'port', ora_err_mesg$, count(*)
from   err$_port   where ora_err_tag$ = 'LEGACY_MIGRATION' group by ora_err_mesg$
order  by target, row_count desc;
