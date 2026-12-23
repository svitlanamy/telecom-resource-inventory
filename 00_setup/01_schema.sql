-- =====================================================================
-- 00_setup/01_schema.sql
-- Telecom resource inventory: creates all tables, keys and constraints.
-- Target: Oracle Database 19c or later (tested target: 23ai Free).
-- Re-runnable: drops the tables first if they exist.
-- Data model: docs/data_model.md
--
-- WARNING: run this in a dedicated schema. It permanently drops (PURGE, no
-- recycle bin) any of your tables named DEVICE, SLOT, CARD, PORT, CUSTOMER,
-- SERVICE, SERVICE_PORT, RESOURCE_ORDER or ORDER_ITEM, and the tables that
-- later sections create (ERR$_DEVICE/SLOT/CARD/PORT, LEGACY_CARD_STG,
-- LEGACY_PORT_STG, DICT_MAP_SRC_TARGET_VALUE, SCAN_PORT_STG, SCAN_LOAD_LOG).
-- =====================================================================

-- Stop at the first error instead of continuing with a half-built schema.
-- This setting stays on for the session, so it also covers 02_test_data.sql
-- when both scripts run in the same session.
whenever sqlerror exit failure rollback

-- ---------------------------------------------------------------------
-- Drop existing tables (children first is not needed: CASCADE CONSTRAINTS)
-- ---------------------------------------------------------------------
begin
  for t in (
    select table_name from user_tables
    where  table_name in ('ORDER_ITEM', 'RESOURCE_ORDER', 'SERVICE_PORT', 'SERVICE',
                          'CUSTOMER', 'PORT', 'CARD', 'SLOT', 'DEVICE',
                          -- tables created by later sections
                          'ERR$_DEVICE', 'ERR$_SLOT', 'ERR$_CARD', 'ERR$_PORT',
                          'LEGACY_CARD_STG', 'LEGACY_PORT_STG', 'DICT_MAP_SRC_TARGET_VALUE',
                          'SCAN_PORT_STG', 'SCAN_LOAD_LOG')
  ) loop
    execute immediate 'drop table ' || t.table_name || ' cascade constraints purge';
  end loop;
end;
/

-- =====================================================================
-- Network inventory
-- =====================================================================

-- A network device installed at a site
create table device (
  device_id   number generated always as identity,
  hostname    varchar2(100) not null,
  device_role varchar2(30)  not null,
  vendor      varchar2(50)  not null,
  model       varchar2(100) not null,
  site_code   varchar2(20)  not null,
  status      varchar2(20)  default 'IN_SERVICE' not null,
  created_at  timestamp     default systimestamp not null,
  constraint pk_device        primary key (device_id),
  constraint uq_device_host   unique (hostname),
  constraint ck_device_role   check (device_role in ('COPPER_ACCESS_NODE', 'EDGE_CONCENTRATOR')),
  constraint ck_device_status check (status in ('PLANNED', 'IN_SERVICE', 'DECOMMISSIONED'))
);

-- A place for a card: on a device, or on another card (a sub-slot)
create table slot (
  slot_id         number generated always as identity,
  device_id       number,
  parent_card_id  number,
  slot_number     number(3) not null,
  constraint pk_slot        primary key (slot_id),
  constraint fk_slot_device foreign key (device_id) references device (device_id),
  -- exactly one parent: a device or a card
  constraint ck_slot_one_parent check (
       (device_id is not null and parent_card_id is null)
    or (device_id is null     and parent_card_id is not null)
  ),
  constraint ck_slot_number check (slot_number >= 0)
);
-- fk_slot_parent_card is added after CARD exists (the two tables reference each other)

-- Slot numbers are unique within their parent.
-- A plain UNIQUE (device_id, slot_number) does not work here: Oracle treats
-- (NULL, 1) and (NULL, 1) as duplicates. These function-based indexes return
-- all-NULL keys for the "other" kind of slot, and all-NULL keys are not indexed.
create unique index uq_slot_device_number on slot (
  case when device_id is not null then device_id   end,
  case when device_id is not null then slot_number end
);
create unique index uq_slot_card_number on slot (
  case when parent_card_id is not null then parent_card_id end,
  case when parent_card_id is not null then slot_number    end
);

-- A card installed in a slot (a card is always in exactly one slot)
create table card (
  card_id        number generated always as identity,
  slot_id        number        not null,
  card_type      varchar2(50)  not null,   -- e.g. CONTROLLER, LINE_CARD, MODULE
  model          varchar2(100) not null,
  serial_number  varchar2(50)  not null,
  status         varchar2(20)  default 'IN_SERVICE' not null,
  installed_at   date          default sysdate not null,
  constraint pk_card        primary key (card_id),
  constraint fk_card_slot   foreign key (slot_id) references slot (slot_id),
  constraint uq_card_serial unique (serial_number),
  constraint ck_card_status check (status in ('IN_SERVICE', 'FAULTY', 'DECOMMISSIONED'))
);

-- One card per slot, not counting decommissioned cards: a replacement can use
-- the slot while the old card keeps its row and history
create unique index uq_card_slot_active on card (
  case when status <> 'DECOMMISSIONED' then slot_id end
);

alter table slot add constraint fk_slot_parent_card
  foreign key (parent_card_id) references card (card_id);

-- Note: the database cannot easily stop a card from being placed in its own
-- sub-slot (a loop). The load procedures check for loops with a hierarchical
-- query before inserting (see 04_hierarchical_queries).

-- A port on a card
create table port (
  port_id      number generated always as identity,
  card_id      number       not null,
  port_number  number(3)    not null,
  port_type    varchar2(10) not null,       -- copper subscriber line or Ethernet speed
  status       varchar2(20) default 'FREE' not null,
  constraint pk_port        primary key (port_id),
  constraint fk_port_card   foreign key (card_id) references card (card_id),
  constraint uq_port_number unique (card_id, port_number),
  constraint ck_port_type   check (port_type in ('VDSL2', '1GE', '10GE', '100GE')),
  constraint ck_port_status check (status in ('FREE', 'RESERVED', 'IN_USE', 'FAULTY'))
);

-- =====================================================================
-- Customers and services
-- =====================================================================

-- The customer number comes from the source system, such as CA.000.001.000
create table customer (
  customer_id    varchar2(14)  not null,
  name           varchar2(200) not null,
  customer_type  varchar2(3)   not null,
  created_at     timestamp     default systimestamp not null,
  constraint pk_customer      primary key (customer_id),
  constraint ck_customer_id   check (regexp_like(customer_id, '^CA\.\d{3}\.\d{3}\.\d{3}$')),
  constraint ck_customer_type check (customer_type in ('B2C', 'B2B'))
);

create table service (
  service_id      number generated always as identity,
  customer_id     varchar2(14) not null,
  service_type    varchar2(20) not null,
  bandwidth_mbps  number(6)    not null,
  status          varchar2(20) default 'PENDING' not null,
  activated_at    date,
  constraint pk_service           primary key (service_id),
  constraint fk_service_customer  foreign key (customer_id) references customer (customer_id),
  -- service_id is already unique; this is the target for fk_order_service
  constraint uq_service_customer  unique (service_id, customer_id),
  constraint ck_service_type      check (service_type in ('INTERNET', 'VPN', 'VOICE')),
  constraint ck_service_bandwidth check (bandwidth_mbps > 0),
  constraint ck_service_status    check (status in ('PENDING', 'ACTIVE', 'SUSPENDED', 'DISCONNECTED')),
  constraint ck_service_activated check (status not in ('ACTIVE', 'SUSPENDED') or activated_at is not null)
);

-- A service connected to a port for a period of time (assignment history)
create table service_port (
  service_port_id  number generated always as identity,
  service_id       number not null,
  port_id          number not null,
  assigned_from    date   not null,
  assigned_to      date,                     -- NULL = still active
  constraint pk_service_port         primary key (service_port_id),
  constraint fk_service_port_service foreign key (service_id) references service (service_id),
  constraint fk_service_port_port    foreign key (port_id)    references port (port_id),
  constraint ck_service_port_dates   check (assigned_to is null or assigned_to >= assigned_from)
);

-- Only one active service per port (history rows have assigned_to filled in,
-- so their key is NULL and they are not in this index)
create unique index uq_service_port_active on service_port (
  case when assigned_to is null then port_id end
);

-- =====================================================================
-- Resource orders
-- =====================================================================

-- A request to set up, change or stop a service
-- The order number comes from the source system, such as RO.010.000.000
-- (05_partitioning shows a monthly-partitioned version of this table)
create table resource_order (
  order_id      varchar2(14) not null,
  customer_id   varchar2(14) not null,
  service_id    number,                      -- can be empty until a NEW order creates the service
  order_type    varchar2(20) not null,
  status        varchar2(20) default 'NEW' not null,
  created_at    timestamp    default systimestamp not null,
  completed_at  timestamp,
  constraint pk_resource_order       primary key (order_id),
  constraint ck_order_id             check (regexp_like(order_id, '^RO\.\d{3}\.\d{3}\.\d{3}$')),
  constraint fk_order_customer       foreign key (customer_id) references customer (customer_id),
  -- the service must belong to the customer on the order (not checked while service_id is NULL)
  constraint fk_order_service        foreign key (service_id, customer_id)
                                     references service (service_id, customer_id),
  constraint ck_order_type           check (order_type in ('NEW', 'MODIFY', 'DISCONNECT')),
  constraint ck_order_status         check (status in ('NEW', 'IN_PROGRESS', 'COMPLETED', 'CANCELLED', 'FAILED')),
  constraint ck_order_completed      check (completed_at is null or completed_at >= created_at),
  constraint ck_order_completed_set  check (status <> 'COMPLETED' or completed_at is not null),
  constraint ck_order_service_set    check (order_type = 'NEW' or service_id is not null)
);

-- One step of an order on one port
create table order_item (
  item_id   number generated always as identity,
  order_id  varchar2(14) not null,
  port_id   number       not null,
  action    varchar2(10) not null,
  status    varchar2(10) default 'PENDING' not null,
  constraint pk_order_item        primary key (item_id),
  constraint fk_order_item_order  foreign key (order_id) references resource_order (order_id),
  constraint fk_order_item_port   foreign key (port_id)  references port (port_id),
  constraint uq_order_item        unique (order_id, port_id, action),
  constraint ck_order_item_action check (action in ('RESERVE', 'ASSIGN', 'RELEASE')),
  constraint ck_order_item_status check (status in ('PENDING', 'DONE', 'FAILED'))
);

-- =====================================================================
-- Indexes on foreign keys
-- Oracle does not create these automatically. Without them, deleting or
-- updating a parent row locks the whole child table, and joins are slower.
-- (FK columns already covered by a unique constraint are skipped.)
-- =====================================================================
create index ix_slot_device          on slot (device_id);
create index ix_slot_parent_card     on slot (parent_card_id);
create index ix_card_slot            on card (slot_id);
create index ix_service_customer     on service (customer_id);
create index ix_service_port_service on service_port (service_id);
create index ix_service_port_port    on service_port (port_id);
create index ix_order_customer       on resource_order (customer_id);
create index ix_order_service        on resource_order (service_id, customer_id);
create index ix_order_item_port      on order_item (port_id);
-- port.card_id: covered by uq_port_number (card_id is its first column)
-- order_item.order_id: covered by uq_order_item (order_id is its first column)

-- =====================================================================
-- Table comments (visible in SQL Developer and the data dictionary)
-- =====================================================================
comment on table device         is 'Network device installed at a site';
comment on table slot           is 'Place for a card, on a device or on a parent card (sub-slot)';
comment on table card           is 'Card installed in a slot; cards can have sub-slots';
comment on table port           is 'Port on a card: VDSL2 copper line or Ethernet port, with status';
comment on table customer       is 'Customer';
comment on table service        is 'Service a customer has';
comment on table service_port   is 'Service connected to a port for a period; assigned_to NULL = active';
comment on table resource_order is 'Request to set up, change or stop a service';
comment on table order_item     is 'One step of a resource order on one port';

-- Quick check: list the tables just created
select table_name from user_tables order by table_name;
