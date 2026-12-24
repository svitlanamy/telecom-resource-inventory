-- =====================================================================
-- 04_reports/services_by_month.sql
-- Report: new, disconnected and active services per month.
--
-- What it shows:
--   * a running total made by a window function: sum(...) over (order by month)
--   * a row for every month, also for months without events
-- The csv file for Tableau is made by export_services.py.
-- Run after 00_setup. Re-runnable.
-- =====================================================================

-- ---------------------------------------------------------------------
-- One row per event: a service was activated or disconnected
-- ---------------------------------------------------------------------
create or replace view v_service_events as
select trunc(s.activated_at, 'MM') as month,
       s.service_type, c.customer_type, s.bandwidth_mbps,
       1 as new_services, 0 as disconnected
from   service s
join   customer c on c.customer_id = s.customer_id
where  s.activated_at is not null
union all
select trunc(sp.assigned_to, 'MM'),
       s.service_type, c.customer_type, s.bandwidth_mbps,
       0, 1
from   service_port sp
join   service s  on s.service_id  = sp.service_id
join   customer c on c.customer_id = s.customer_id
where  s.status = 'Disconnected'
and    sp.assigned_to is not null;

-- ---------------------------------------------------------------------
-- Count per month, then a running total
--   Why the cross join: a group without events in a month still needs
--   a row, or its active total would be missing from the chart.
-- ---------------------------------------------------------------------
create or replace view v_services_by_month as
with months as (
  select add_months(first_month, level - 1) as month
  from  (select min(month) as first_month, max(month) as last_month
         from   v_service_events)
  connect by level <= months_between(last_month, first_month) + 1
),
groups as (
  select distinct service_type, customer_type, bandwidth_mbps
  from   v_service_events
),
monthly as (
  select m.month, g.service_type, g.customer_type, g.bandwidth_mbps,
         nvl(sum(e.new_services), 0) as new_services,
         nvl(sum(e.disconnected), 0) as disconnected
  from   months m
  cross  join groups g
  left   join v_service_events e on  e.month          = m.month
                                 and e.service_type   = g.service_type
                                 and e.customer_type  = g.customer_type
                                 and e.bandwidth_mbps = g.bandwidth_mbps
  group  by m.month, g.service_type, g.customer_type, g.bandwidth_mbps
)
select x.*,
       sum(new_services - disconnected) over (
         partition by service_type, customer_type, bandwidth_mbps
         order by month) as active_services
from   monthly x;

-- ---------------------------------------------------------------------
-- Check: the last running total and the service table must give the
-- same number
-- ---------------------------------------------------------------------
select (select sum(active_services) from v_services_by_month
        where  month = (select max(month) from v_services_by_month)) as from_view,
       (select count(*) from service
        where  status in ('Active', 'Suspended')) as from_table
from   dual;
