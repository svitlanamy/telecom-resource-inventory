-- =====================================================================
-- 03_orders_etl/pkg_service_provisioning.sql
-- Package that carries out orders: connects new services, disconnects old ones.
--
--   step                order         service        port
--   NEW order loaded    New           -              -
--   reserve_port        In-Progress   Pending        Free -> Reserved
--   complete_order      Completed     Active         Reserved -> In-Service
--
--   DISCONNECT order    New           Active         In-Service
--   disconnect_service  Completed     Disconnected   In-Service -> Free
--
-- What it shows:
--   * one transaction for the order, the service and the port
--   * row locks: two sessions can never reserve the same port
-- Run after 01_migration (it uses v_card_location). Re-runnable.
-- =====================================================================
create or replace package pkg_service_provisioning as

  -- Finds a free port at the site, creates the service and reserves the port.
  -- Does not commit: the caller decides.
  procedure reserve_port (
    p_order_id       varchar2,
    p_site_code      varchar2,
    p_service_type   varchar2,
    p_bandwidth_mbps number
  );

  -- Connects the service to its reserved port and closes the order.
  -- Does not commit: the caller decides.
  procedure complete_order (p_order_id varchar2);

  -- Carries out a DISCONNECT order: releases the port and ends the service.
  -- Does not commit: the caller decides.
  procedure disconnect_service (p_order_id varchar2);

end pkg_service_provisioning;
/

create or replace package body pkg_service_provisioning as

  -- Returns a free port at the site and locks it until the caller commits.
  --   B2C customers get a copper line (VDSL2), B2B a 10GE port on an edge module.
  --   skip locked: a port that another session is reserving now is passed over.
  function find_free_port (p_site_code varchar2, p_customer_type varchar2) return number is
    v_port_id port.port_id%type;

    cursor c_free_port is
      select p.port_id
      from   port p
      where  p.status = 'Free'
      and    p.card_id in (
               select c.card_id
               from   v_card_location l
               join   device d on d.hostname = l.hostname
               join   card c   on c.card_id  = l.card_id
               where  d.site_code = p_site_code
               and    d.status    = 'Installed'
               and    c.status    = 'Installed'
               and    c.card_type = case p_customer_type when 'B2C' then 'LINE_CARD' else 'MODULE' end)
      and    p.port_type = case p_customer_type when 'B2C' then 'VDSL2' else '10GE' end
      order  by p.port_id
      for update of p.status skip locked;
  begin
    open c_free_port;
    fetch c_free_port into v_port_id;
    close c_free_port;

    if v_port_id is null then
      raise_application_error(-20011, 'No free port for ' || p_customer_type || ' at site ' || p_site_code);
    end if;
    return v_port_id;
  end find_free_port;

  procedure reserve_port (
    p_order_id       varchar2,
    p_site_code      varchar2,
    p_service_type   varchar2,
    p_bandwidth_mbps number
  ) is
    v_customer_id   customer.customer_id%type;
    v_customer_type customer.customer_type%type;
    v_service_id    service.service_id%type;
    v_port_id       port.port_id%type;
  begin
    -- 1. Lock the order, so two sessions cannot work on it at the same time
    begin
      select o.customer_id, c.customer_type
      into   v_customer_id, v_customer_type
      from   resource_order o
      join   customer c on c.customer_id = o.customer_id
      where  o.order_id   = p_order_id
      and    o.order_type = 'NEW'
      and    o.status     = 'New'
      for update of o.status;
    exception
      when no_data_found then
        raise_application_error(-20010, 'Order ' || p_order_id || ' does not exist or is not a NEW order with status New');
    end;

    -- 2. Choose the port
    v_port_id := find_free_port(p_site_code, v_customer_type);

    -- 3. Create the service; it becomes Active when the order is completed
    insert into service (customer_id, service_type, bandwidth_mbps, status)
    values (v_customer_id, p_service_type, p_bandwidth_mbps, 'Pending')
    returning service_id into v_service_id;

    -- 4. Reserve the port and move the order forward
    update port set status = 'Reserved' where port_id = v_port_id;

    insert into order_item (order_id, port_id, action)
    values (p_order_id, v_port_id, 'RESERVE');

    update resource_order
    set    service_id = v_service_id,
           status     = 'In-Progress'
    where  order_id   = p_order_id;
  end reserve_port;

  procedure complete_order (p_order_id varchar2) is
    v_service_id service.service_id%type;
    v_port_id    port.port_id%type;
  begin
    -- 1. Lock the order and find the port reserved for it
    begin
      select o.service_id, i.port_id
      into   v_service_id, v_port_id
      from   resource_order o
      join   order_item i on i.order_id = o.order_id
      where  o.order_id   = p_order_id
      and    o.order_type = 'NEW'
      and    o.status     = 'In-Progress'
      and    i.action     = 'RESERVE'
      and    i.status     = 'Pending'
      for update of o.status;
    exception
      when no_data_found then
        raise_application_error(-20012, 'Order ' || p_order_id || ' has no reserved port to complete');
    end;

    -- 2. The port is now used
    update port set status = 'In-Service'
    where  port_id = v_port_id and status = 'Reserved';

    if sql%rowcount = 0 then
      raise_application_error(-20013, 'The port of order ' || p_order_id || ' is not Reserved');
    end if;

    -- 3. Connect the service to the port and activate it
    insert into service_port (service_id, port_id, assigned_from)
    values (v_service_id, v_port_id, sysdate);

    update service
    set    status       = 'Active',
           activated_at = sysdate
    where  service_id   = v_service_id;

    -- 4. Close the reservation, record the assignment and complete the order
    update order_item set status = 'Done'
    where  order_id = p_order_id and port_id = v_port_id and action = 'RESERVE';

    insert into order_item (order_id, port_id, action, status)
    values (p_order_id, v_port_id, 'ASSIGN', 'Done');

    update resource_order
    set    status       = 'Completed',
           completed_at = systimestamp
    where  order_id     = p_order_id;
  end complete_order;

  procedure disconnect_service (p_order_id varchar2) is
    v_service_id service.service_id%type;
    v_port_id    port.port_id%type;
  begin
    -- 1. Lock the order and the service, and find the port in use
    begin
      select s.service_id, sp.port_id
      into   v_service_id, v_port_id
      from   resource_order o
      join   service s       on s.service_id  = o.service_id
      join   service_port sp on sp.service_id = s.service_id
      where  o.order_id   = p_order_id
      and    o.order_type = 'DISCONNECT'
      and    o.status     = 'New'
      and    s.status     in ('Active', 'Suspended')
      and    sp.assigned_to is null
      for update of o.status, s.status;
    exception
      when no_data_found then
        raise_application_error(-20014, 'Order ' || p_order_id || ' has no active service to disconnect');
    end;

    -- 2. Release the port. If it is broken, the next scan sets it to Faulty
    update port set status = 'Free'
    where  port_id = v_port_id and status = 'In-Service';

    if sql%rowcount = 0 then
      raise_application_error(-20015, 'The port of order ' || p_order_id || ' is not In-Service');
    end if;

    -- 3. End the assignment but keep the row: it is the history of the port
    update service_port set assigned_to = sysdate
    where  service_id = v_service_id and port_id = v_port_id and assigned_to is null;

    update service set status = 'Disconnected'
    where  service_id = v_service_id;

    -- 4. Record the release and complete the order
    insert into order_item (order_id, port_id, action, status)
    values (p_order_id, v_port_id, 'RELEASE', 'Done');

    update resource_order
    set    status       = 'Completed',
           completed_at = systimestamp
    where  order_id     = p_order_id;
  end disconnect_service;

end pkg_service_provisioning;
/
