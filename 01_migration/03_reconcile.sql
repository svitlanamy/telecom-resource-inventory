-- =====================================================================
-- 01_migration/03_reconcile.sql
-- Source-to-target reconciliation after the legacy inventory migration.
-- Rule: every source record ends up either in the target or in an error log.
-- Run right after 02_migrate_inventory.sql. Later, new orders change the status
-- of migrated ports, and checks 3 and 5 would report that as a difference.
-- =====================================================================

column entity          format a10
column hostname        format a15
column card_path       format a10
column check_result    format a12
column source_checksum format 99999999999999999
column target_checksum format 99999999999999999

-- ---------------------------------------------------------------------
-- 1. Counts: source = loaded + rejected, for devices, cards and ports
-- ---------------------------------------------------------------------
with
src_dev as (select count(distinct host_norm) as n from v_legacy_card),
tgt_dev as (select count(*) as n from device
            where hostname in (select host_norm from v_legacy_card)),
err_dev as (select count(*) as n from err$_device where ora_err_tag$ = 'LEGACY_MIGRATION'),
src_card as (select count(*) as n from v_legacy_card where rn = 1),
tgt_card as (select count(*) as n from card
             where serial_number in (select trim(serial_number) from legacy_card_stg)),
err_card as (select count(*) as n from err$_card where ora_err_tag$ = 'LEGACY_MIGRATION'),
src_port as (select count(*) as n from v_legacy_port where rn = 1),
tgt_port as (select count(*) as n from v_port_location
             where hostname in (select host_norm from v_legacy_port)),
err_port as (select count(*) as n from err$_port where ora_err_tag$ = 'LEGACY_MIGRATION')
select 'device' as entity, s.n as source, t.n as loaded, e.n as rejected,
       s.n - t.n - e.n as difference,
       case when s.n = t.n + e.n then 'PASS' else 'FAIL' end as check_result
from   src_dev s, tgt_dev t, err_dev e
union all
select 'card', s.n, t.n, e.n, s.n - t.n - e.n,
       case when s.n = t.n + e.n then 'PASS' else 'FAIL' end
from   src_card s, tgt_card t, err_card e
union all
select 'port', s.n, t.n, e.n, s.n - t.n - e.n,
       case when s.n = t.n + e.n then 'PASS' else 'FAIL' end
from   src_port s, tgt_port t, err_port e;

-- ---------------------------------------------------------------------
-- 2. Key match: source ports that are not in the target, with the likely reason
--    (expected: only the rejected ones)
-- ---------------------------------------------------------------------
select src.host_norm as hostname, src.card_path, count(*) as missing_ports,
       case
         when not exists (select 1 from device d where d.hostname = src.host_norm)
           then 'device rejected'
         when not exists (select 1 from v_legacy_card c
                          where c.host_norm = src.host_norm and c.card_path = src.card_path)
           then 'no card in this slot in the export'
         when exists (select 1 from v_card_location cl
                      where cl.hostname = src.host_norm and cl.card_path = src.card_path)
           then 'port missing on a loaded card'
         else 'card rejected'
       end as likely_reason
from  (select host_norm, card_path, port_no from v_legacy_port where rn = 1
       minus
       select hostname, card_path, port_number from v_port_location) src
group  by src.host_norm, src.card_path
order  by src.host_norm, src.card_path;

-- ---------------------------------------------------------------------
-- 3. Port content: mapped type and status must match the newest source row
--    (expected: 0 mismatches)
-- ---------------------------------------------------------------------
select count(*) as port_mismatches
from   v_legacy_port src
join   v_port_location tgt
       on  tgt.hostname    = src.host_norm
       and tgt.card_path   = src.card_path
       and tgt.port_number = src.port_no
left join dict_map_src_target_value mt  on mt.domain  = 'PORT_TYPE'   and mt.source_value  = upper(trim(src.port_type))
left join dict_map_src_target_value mst on mst.domain = 'PORT_STATUS' and mst.source_value = upper(trim(src.port_status))
where  src.rn = 1
and   (tgt.port_type <> mt.target_value or tgt.status <> mst.target_value);

-- ---------------------------------------------------------------------
-- 4. Card content: type, model, serial number and mapped status must match
--    (expected: 0 mismatches)
-- ---------------------------------------------------------------------
select count(*) as card_mismatches
from   v_legacy_card src
join   v_card_location cl
       on  cl.hostname  = src.host_norm
       and cl.card_path = src.card_path
join   card c on c.card_id = cl.card_id
left join dict_map_src_target_value ms on ms.domain = 'CARD_STATUS' and ms.source_value = upper(trim(src.card_status))
where  src.rn = 1
and   (c.card_type     <> src.card_type
    or c.model         <> src.card_model
    or c.serial_number <> trim(src.serial_number)
    or c.status        <> ms.target_value);

-- ---------------------------------------------------------------------
-- 5. Checksum over all loaded ports: one number per side, and they must be equal
--    (a join, not a correlated EXISTS: EXISTS ran the view once per source port)
-- ---------------------------------------------------------------------
select source_checksum, target_checksum,
       case when source_checksum = target_checksum then 'PASS' else 'FAIL' end as check_result
from (
  select
    (select sum(ora_hash(src.host_norm || '|' || src.card_path || '|' || src.port_no
                         || '|' || mt.target_value || '|' || mst.target_value))
     from   v_legacy_port src
     join   v_port_location t
            on  t.hostname    = src.host_norm
            and t.card_path   = src.card_path
            and t.port_number = src.port_no
     join   dict_map_src_target_value mt  on mt.domain  = 'PORT_TYPE'   and mt.source_value  = upper(trim(src.port_type))
     join   dict_map_src_target_value mst on mst.domain = 'PORT_STATUS' and mst.source_value = upper(trim(src.port_status))
     where  src.rn = 1)                                             as source_checksum,
    (select sum(ora_hash(hostname || '|' || card_path || '|' || port_number
                         || '|' || port_type || '|' || status))
     from   v_port_location
     where  hostname in (select host_norm from v_legacy_port))      as target_checksum
  from dual
);
