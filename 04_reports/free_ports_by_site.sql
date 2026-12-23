-- =====================================================================
-- 04_reports/free_ports_by_site.sql
-- Report: how many ports each site can still sell.
--
-- What it shows:
--   * conditional aggregation: one row per site, port statuses as columns
--   * the same rules as pkg_service_provisioning, so a port that is free
--     here is a port that reserve_port can use
-- Run after 01_migration (it uses v_card_location). Re-runnable.
-- =====================================================================

-- ---------------------------------------------------------------------
-- One row per site and port type
--   VDSL2 on line cards is sold to B2C customers, 10GE on modules to B2B.
--   used_ports:   In-Service or Reserved
--   free_ports:   Free, and the card and the device are Installed
--   broken_ports: the rest: Faulty, or Free on a card that does not work
-- ---------------------------------------------------------------------
create or replace view v_free_ports_by_site as
select x.*,
       total_ports - used_ports - free_ports    as broken_ports,
       round(100 * free_ports / total_ports, 1) as free_pct
from (
  select d.site_code,
         p.port_type,
         count(*) as total_ports,
         count(case when p.status in ('In-Service', 'Reserved') then 1 end) as used_ports,
         count(case when p.status = 'Free'
                     and c.status = 'Installed'
                     and d.status = 'Installed' then 1 end) as free_ports
  from   port p
  join   card c            on c.card_id  = p.card_id
  join   v_card_location l on l.card_id  = c.card_id
  join   device d          on d.hostname = l.hostname
  where  (p.port_type = 'VDSL2' and c.card_type = 'LINE_CARD')
  or     (p.port_type = '10GE'  and c.card_type = 'MODULE')
  group  by d.site_code, p.port_type
) x;

-- ---------------------------------------------------------------------
-- The 10 sites with the smallest share of free ports, for each port type
-- ---------------------------------------------------------------------
column site_code format a10

select port_type, site_code, total_ports, used_ports, broken_ports, free_ports, free_pct
from (
  select v.*,
         row_number() over (partition by port_type
                            order by free_pct, site_code) as rn
  from   v_free_ports_by_site v
)
where  rn <= 10
order  by port_type, rn;
