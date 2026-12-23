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
-- LEGACY_PORT_STG, MAP_VALUE).
-- =====================================================================

-- Stop at the first error instead of continuing with a half-built schema.
-- This setting stays on for the session, so it also covers 02_test_data.sql
-- when both scripts run in the same session.
WHENEVER SQLERROR EXIT FAILURE ROLLBACK

-- ---------------------------------------------------------------------
-- Drop existing tables (children first is not needed: CASCADE CONSTRAINTS)
-- ---------------------------------------------------------------------
BEGIN
  FOR t IN (
    SELECT table_name FROM user_tables
    WHERE  table_name IN ('ORDER_ITEM', 'RESOURCE_ORDER', 'SERVICE_PORT', 'SERVICE',
                          'CUSTOMER', 'PORT', 'CARD', 'SLOT', 'DEVICE',
                          -- tables created by later sections
                          'ERR$_DEVICE', 'ERR$_SLOT', 'ERR$_CARD', 'ERR$_PORT',
                          'LEGACY_CARD_STG', 'LEGACY_PORT_STG', 'MAP_VALUE')
  ) LOOP
    EXECUTE IMMEDIATE 'DROP TABLE ' || t.table_name || ' CASCADE CONSTRAINTS PURGE';
  END LOOP;
END;
/

-- =====================================================================
-- Network inventory
-- =====================================================================

-- A network device installed at a site
CREATE TABLE device (
  device_id   NUMBER GENERATED ALWAYS AS IDENTITY,
  hostname    VARCHAR2(100) NOT NULL,
  device_role VARCHAR2(30)  NOT NULL,
  vendor      VARCHAR2(50)  NOT NULL,
  model       VARCHAR2(100) NOT NULL,
  site_code   VARCHAR2(20)  NOT NULL,
  status      VARCHAR2(20)  DEFAULT 'IN_SERVICE' NOT NULL,
  created_at  TIMESTAMP     DEFAULT SYSTIMESTAMP NOT NULL,
  CONSTRAINT pk_device        PRIMARY KEY (device_id),
  CONSTRAINT uq_device_host   UNIQUE (hostname),
  CONSTRAINT ck_device_role   CHECK (device_role IN ('COPPER_ACCESS_NODE', 'EDGE_CONCENTRATOR')),
  CONSTRAINT ck_device_status CHECK (status IN ('PLANNED', 'IN_SERVICE', 'DECOMMISSIONED'))
);

-- A place for a card: on a device, or on another card (a sub-slot)
CREATE TABLE slot (
  slot_id         NUMBER GENERATED ALWAYS AS IDENTITY,
  device_id       NUMBER,
  parent_card_id  NUMBER,
  slot_number     NUMBER(3) NOT NULL,
  CONSTRAINT pk_slot        PRIMARY KEY (slot_id),
  CONSTRAINT fk_slot_device FOREIGN KEY (device_id) REFERENCES device (device_id),
  -- exactly one parent: a device or a card
  CONSTRAINT ck_slot_one_parent CHECK (
       (device_id IS NOT NULL AND parent_card_id IS NULL)
    OR (device_id IS NULL     AND parent_card_id IS NOT NULL)
  ),
  CONSTRAINT ck_slot_number CHECK (slot_number >= 0)
);
-- fk_slot_parent_card is added after CARD exists (the two tables reference each other)

-- Slot numbers are unique within their parent.
-- A plain UNIQUE (device_id, slot_number) does not work here: Oracle treats
-- (NULL, 1) and (NULL, 1) as duplicates. These function-based indexes return
-- all-NULL keys for the "other" kind of slot, and all-NULL keys are not indexed.
CREATE UNIQUE INDEX uq_slot_device_number ON slot (
  CASE WHEN device_id IS NOT NULL THEN device_id   END,
  CASE WHEN device_id IS NOT NULL THEN slot_number END
);
CREATE UNIQUE INDEX uq_slot_card_number ON slot (
  CASE WHEN parent_card_id IS NOT NULL THEN parent_card_id END,
  CASE WHEN parent_card_id IS NOT NULL THEN slot_number    END
);

-- A card installed in a slot (a card is always in exactly one slot)
CREATE TABLE card (
  card_id        NUMBER GENERATED ALWAYS AS IDENTITY,
  slot_id        NUMBER        NOT NULL,
  card_type      VARCHAR2(50)  NOT NULL,   -- e.g. CONTROLLER, LINE_CARD, MODULE
  model          VARCHAR2(100) NOT NULL,
  serial_number  VARCHAR2(50)  NOT NULL,
  status         VARCHAR2(20)  DEFAULT 'IN_SERVICE' NOT NULL,
  installed_at   DATE          DEFAULT SYSDATE NOT NULL,
  CONSTRAINT pk_card        PRIMARY KEY (card_id),
  CONSTRAINT fk_card_slot   FOREIGN KEY (slot_id) REFERENCES slot (slot_id),
  CONSTRAINT uq_card_slot   UNIQUE (slot_id),           -- one card per slot
  CONSTRAINT uq_card_serial UNIQUE (serial_number),
  CONSTRAINT ck_card_status CHECK (status IN ('IN_SERVICE', 'FAULTY', 'DECOMMISSIONED'))
);

ALTER TABLE slot ADD CONSTRAINT fk_slot_parent_card
  FOREIGN KEY (parent_card_id) REFERENCES card (card_id);

-- Note: the database cannot easily stop a card from being placed in its own
-- sub-slot (a loop). The load procedures check for loops with a hierarchical
-- query before inserting (see 04_hierarchical_queries).

-- A port on a card
CREATE TABLE port (
  port_id      NUMBER GENERATED ALWAYS AS IDENTITY,
  card_id      NUMBER       NOT NULL,
  port_number  NUMBER(3)    NOT NULL,
  port_type    VARCHAR2(10) NOT NULL,       -- copper subscriber line or Ethernet speed
  status       VARCHAR2(20) DEFAULT 'FREE' NOT NULL,
  CONSTRAINT pk_port        PRIMARY KEY (port_id),
  CONSTRAINT fk_port_card   FOREIGN KEY (card_id) REFERENCES card (card_id),
  CONSTRAINT uq_port_number UNIQUE (card_id, port_number),
  CONSTRAINT ck_port_type   CHECK (port_type IN ('VDSL2', '1GE', '10GE', '100GE')),
  CONSTRAINT ck_port_status CHECK (status IN ('FREE', 'RESERVED', 'IN_USE', 'FAULTY'))
);

-- =====================================================================
-- Customers and services
-- =====================================================================

CREATE TABLE customer (
  customer_id    NUMBER GENERATED ALWAYS AS IDENTITY,
  cust_code      VARCHAR2(20)  NOT NULL,
  name           VARCHAR2(200) NOT NULL,
  customer_type  VARCHAR2(3)   NOT NULL,
  created_at     TIMESTAMP     DEFAULT SYSTIMESTAMP NOT NULL,
  CONSTRAINT pk_customer      PRIMARY KEY (customer_id),
  CONSTRAINT uq_customer_code UNIQUE (cust_code),
  CONSTRAINT ck_customer_type CHECK (customer_type IN ('B2C', 'B2B'))
);

CREATE TABLE service (
  service_id      NUMBER GENERATED ALWAYS AS IDENTITY,
  customer_id     NUMBER       NOT NULL,
  service_type    VARCHAR2(20) NOT NULL,
  bandwidth_mbps  NUMBER(6)    NOT NULL,
  status          VARCHAR2(20) DEFAULT 'PENDING' NOT NULL,
  activated_at    DATE,
  CONSTRAINT pk_service           PRIMARY KEY (service_id),
  CONSTRAINT fk_service_customer  FOREIGN KEY (customer_id) REFERENCES customer (customer_id),
  -- service_id is already unique; this is the target for fk_order_service
  CONSTRAINT uq_service_customer  UNIQUE (service_id, customer_id),
  CONSTRAINT ck_service_type      CHECK (service_type IN ('INTERNET', 'VPN', 'VOICE')),
  CONSTRAINT ck_service_bandwidth CHECK (bandwidth_mbps > 0),
  CONSTRAINT ck_service_status    CHECK (status IN ('PENDING', 'ACTIVE', 'SUSPENDED', 'DISCONNECTED')),
  CONSTRAINT ck_service_activated CHECK (status NOT IN ('ACTIVE', 'SUSPENDED') OR activated_at IS NOT NULL)
);

-- A service connected to a port for a period of time (assignment history)
CREATE TABLE service_port (
  service_port_id  NUMBER GENERATED ALWAYS AS IDENTITY,
  service_id       NUMBER NOT NULL,
  port_id          NUMBER NOT NULL,
  assigned_from    DATE   NOT NULL,
  assigned_to      DATE,                     -- NULL = still active
  CONSTRAINT pk_service_port         PRIMARY KEY (service_port_id),
  CONSTRAINT fk_service_port_service FOREIGN KEY (service_id) REFERENCES service (service_id),
  CONSTRAINT fk_service_port_port    FOREIGN KEY (port_id)    REFERENCES port (port_id),
  CONSTRAINT ck_service_port_dates   CHECK (assigned_to IS NULL OR assigned_to >= assigned_from)
);

-- Only one active service per port (history rows have assigned_to filled in,
-- so their key is NULL and they are not in this index)
CREATE UNIQUE INDEX uq_service_port_active ON service_port (
  CASE WHEN assigned_to IS NULL THEN port_id END
);

-- =====================================================================
-- Resource orders
-- =====================================================================

-- A request to set up, change or stop a service
-- (05_partitioning shows a monthly-partitioned version of this table)
CREATE TABLE resource_order (
  order_id      NUMBER GENERATED ALWAYS AS IDENTITY,
  customer_id   NUMBER       NOT NULL,
  service_id    NUMBER,                      -- can be empty until a NEW order creates the service
  order_type    VARCHAR2(20) NOT NULL,
  status        VARCHAR2(20) DEFAULT 'NEW' NOT NULL,
  created_at    TIMESTAMP    DEFAULT SYSTIMESTAMP NOT NULL,
  completed_at  TIMESTAMP,
  CONSTRAINT pk_resource_order       PRIMARY KEY (order_id),
  CONSTRAINT fk_order_customer       FOREIGN KEY (customer_id) REFERENCES customer (customer_id),
  -- the service must belong to the customer on the order (not checked while service_id is NULL)
  CONSTRAINT fk_order_service        FOREIGN KEY (service_id, customer_id)
                                     REFERENCES service (service_id, customer_id),
  CONSTRAINT ck_order_type           CHECK (order_type IN ('NEW', 'MODIFY', 'DISCONNECT')),
  CONSTRAINT ck_order_status         CHECK (status IN ('NEW', 'IN_PROGRESS', 'COMPLETED', 'CANCELLED', 'FAILED')),
  CONSTRAINT ck_order_completed      CHECK (completed_at IS NULL OR completed_at >= created_at),
  CONSTRAINT ck_order_completed_set  CHECK (status <> 'COMPLETED' OR completed_at IS NOT NULL),
  CONSTRAINT ck_order_service_set    CHECK (order_type = 'NEW' OR service_id IS NOT NULL)
);

-- One step of an order on one port
CREATE TABLE order_item (
  item_id   NUMBER GENERATED ALWAYS AS IDENTITY,
  order_id  NUMBER       NOT NULL,
  port_id   NUMBER       NOT NULL,
  action    VARCHAR2(10) NOT NULL,
  status    VARCHAR2(10) DEFAULT 'PENDING' NOT NULL,
  CONSTRAINT pk_order_item        PRIMARY KEY (item_id),
  CONSTRAINT fk_order_item_order  FOREIGN KEY (order_id) REFERENCES resource_order (order_id),
  CONSTRAINT fk_order_item_port   FOREIGN KEY (port_id)  REFERENCES port (port_id),
  CONSTRAINT uq_order_item        UNIQUE (order_id, port_id, action),
  CONSTRAINT ck_order_item_action CHECK (action IN ('RESERVE', 'ASSIGN', 'RELEASE')),
  CONSTRAINT ck_order_item_status CHECK (status IN ('PENDING', 'DONE', 'FAILED'))
);

-- =====================================================================
-- Indexes on foreign keys
-- Oracle does not create these automatically. Without them, deleting or
-- updating a parent row locks the whole child table, and joins are slower.
-- (FK columns already covered by a unique constraint are skipped.)
-- =====================================================================
CREATE INDEX ix_slot_device          ON slot (device_id);
CREATE INDEX ix_slot_parent_card     ON slot (parent_card_id);
CREATE INDEX ix_service_customer     ON service (customer_id);
CREATE INDEX ix_service_port_service ON service_port (service_id);
CREATE INDEX ix_service_port_port    ON service_port (port_id);
CREATE INDEX ix_order_customer       ON resource_order (customer_id);
CREATE INDEX ix_order_service        ON resource_order (service_id, customer_id);
CREATE INDEX ix_order_item_port      ON order_item (port_id);
-- card.slot_id: covered by uq_card_slot
-- port.card_id: covered by uq_port_number (card_id is its first column)
-- order_item.order_id: covered by uq_order_item (order_id is its first column)

-- =====================================================================
-- Table comments (visible in SQL Developer and the data dictionary)
-- =====================================================================
COMMENT ON TABLE device         IS 'Network device installed at a site';
COMMENT ON TABLE slot           IS 'Place for a card, on a device or on a parent card (sub-slot)';
COMMENT ON TABLE card           IS 'Card installed in a slot; cards can have sub-slots';
COMMENT ON TABLE port           IS 'Port on a card: VDSL2 copper line or Ethernet port, with status';
COMMENT ON TABLE customer       IS 'Customer';
COMMENT ON TABLE service        IS 'Service a customer has';
COMMENT ON TABLE service_port   IS 'Service connected to a port for a period; assigned_to NULL = active';
COMMENT ON TABLE resource_order IS 'Request to set up, change or stop a service';
COMMENT ON TABLE order_item     IS 'One step of a resource order on one port';

-- Quick check: list the tables just created
SELECT table_name FROM user_tables ORDER BY table_name;
