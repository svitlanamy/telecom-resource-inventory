-- =====================================================================
-- 02_discovery_feed/02_scan_views.sql
-- Views over the daily port scan: one cleans it, one reports problems.
--
-- What it shows:
--   * cleansing in a view, the staging rows stay as they arrived
--   * de-duplication: the newest scan of each port wins
-- Run after 01_staging_tables.sql. Re-runnable.
-- =====================================================================

-- ---------------------------------------------------------------------
-- Clean view over the port scan
--   new_status: what the scan says about the hardware. Free only means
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
           when 'fault' then 'Faulty'
           when 'up'    then 'Free'
           when 'down'  then 'Free'
         end                                            as new_status
  from   scan_port_stg p
) x;

-- ---------------------------------------------------------------------
-- Report: broken ports that are reserved or in use. Someone has to look at them.
-- ---------------------------------------------------------------------
create or replace view v_broken_used_port as
select pl.hostname, pl.port_name, pl.status
from   v_scan_port v
join   v_port_location pl on  pl.hostname    = v.host_norm
                          and pl.card_path   = v.card_path
                          and pl.port_number = v.port_no
where  v.rn = 1
and    v.new_status = 'Faulty'
and    pl.status in ('Reserved', 'In-Service');
