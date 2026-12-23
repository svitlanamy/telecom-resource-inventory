-- =====================================================================
-- 02_discovery_feed/02_merge_port_status.sql
-- Updates port statuses in the inventory from the daily scan.
--
-- What it shows:
--   * cleansing in a view, the staging rows stay as they arrived
--   * de-duplication: the newest scan of each port wins
--   * idempotent merge: only ports that differ are updated, so a second run
--     changes 0 rows
-- Run after 01_scan_feed.sql. Re-runnable.
-- =====================================================================

-- ---------------------------------------------------------------------
-- Clean view over the port scan
--   new_status: what the scan says about the hardware. FREE only means
--               "not broken"; the scan does not know about customers.
--               An unknown link state gives NULL.
--   rn = 1: the newest row for each port
-- ---------------------------------------------------------------------
create or replace view v_scan_port as
select x.*,
       row_number() over (partition by x.host_norm, x.card_path, x.port_no
                          order by x.scanned_at desc) as rn
from (
  select p.*,
         lower(trim(p.hostname))                        as host_norm,
         trim(p.slot_path)                              as card_path,
         to_number(regexp_substr(p.port_number, '\d+')) as port_no,
         case lower(trim(p.link_state))
           when 'fault' then 'FAULTY'
           when 'up'    then 'FREE'
           when 'down'  then 'FREE'
         end                                            as new_status
  from   scan_port_stg p
) x;

-- ---------------------------------------------------------------------
-- Merge: FREE -> FAULTY when a port broke, FAULTY -> FREE when it works again
--   RESERVED and IN_USE belong to the orders, so the scan never changes them.
--   An unknown (NULL) new status changes nothing: NULL never passes the <> test.
--   There is no insert: ports on new cards are not handled yet.
-- ---------------------------------------------------------------------
merge into port p
using (
  select c.card_id, v.port_no, v.new_status
  from   v_scan_port v
  join   v_card_location c on  c.hostname  = v.host_norm
                           and c.card_path = v.card_path
  where  v.rn = 1
) s
on (p.card_id = s.card_id and p.port_number = s.port_no)
when matched then update
  set   p.status = s.new_status
  where p.status in ('FREE', 'FAULTY')
  and   p.status <> s.new_status;

commit;

-- ---------------------------------------------------------------------
-- Report: broken ports that are reserved or in use. Someone has to look at them.
-- ---------------------------------------------------------------------
select pl.hostname, pl.port_name, pl.status, v.link_state
from   v_scan_port v
join   v_port_location pl on  pl.hostname    = v.host_norm
                          and pl.card_path   = v.card_path
                          and pl.port_number = v.port_no
where  v.rn = 1
and    v.new_status = 'FAULTY'
and    pl.status in ('RESERVED', 'IN_USE')
order  by pl.hostname, pl.port_name;
