# Data model: telecom resource inventory

The database tracks network equipment of two kinds, copper access nodes (Alcatel-Lucent 7302 ISAM, Huawei MA5600T) and edge concentrators (Cisco ASR 9000, Juniper MX): what is installed where, the customers and services that use it, and the orders that reserve or release equipment for those services.

## The big picture

The model has three areas. Network inventory is the physical equipment. Customers and services is who uses it. Resource orders are the changes that connect the two.

```mermaid
flowchart LR
  subgraph NET["Network inventory"]
    D[Device] --> S[Slot] --> C[Card] --> P[Port]
  end
  subgraph CUS["Customers and services"]
    CU[Customer] --> SV[Service]
  end
  subgraph ORD["Resource orders"]
    RO[Resource order] --> OI[Order item]
  end
  SV -- "runs on" --> P
  CU -- "places" --> RO
  OI -- "reserves or releases" --> P
```

## How equipment fits together

A device has slots. A card sits in a slot. Some cards have their own slots (sub-slots) that hold smaller cards, so cards can nest. Ports are on cards. A customer's service is connected to a port.

Example of one device:

```mermaid
flowchart TD
  R["Edge concentrator: edge-site-001-01 (Cisco ASR 9006)"] --> S0["Slot 0"]
  R --> S1["Slot 1"]
  S0 --> C0["Card: route switch processor"]
  S1 --> C1["Card: A9K-MOD400 modular line card"]
  C1 --> SS1["Bay 0"]
  C1 --> SS2["Bay 1"]
  SS1 --> M1["Module: 20 x 10GE"]
  SS2 --> M2["Module: 2 x 100GE"]
  M1 --> P1["Port 1 (IN_USE)"]
  M1 --> P2["Port 2 (FREE)"]
  M2 --> P3["Port 1 (RESERVED)"]
  P1 -. "service: Internet 1 Gbps" .-> SV1["Customer: ACME Corp"]
```

## Tables in plain words

| Table | What one row is | Example |
| --- | --- | --- |
| `device` | A network device at a site: a copper access node (serves home lines) or an edge concentrator (aggregates traffic, serves business customers) | can-site-001-01, Alcatel-Lucent 7302 ISAM FD |
| `slot` | A place for a card, on a device or on another card | edge-site-001-01, slot 1 |
| `card` | A card installed in a slot | modular line card, serial ABC123 |
| `port` | A port on a card: a VDSL2 copper line or an Ethernet port, with its status | port 12, VDSL2, IN_USE |
| `customer` | A customer | ACME Corp, B2B |
| `service` | A service a customer has | Internet, 1000 Mbps, ACTIVE |
| `service_port` | A service connected to a port for a period of time | Internet service on port 1 since 2026-03-01 |
| `resource_order` | A request to set up, change or stop a service | NEW order for ACME Corp |
| `order_item` | One step of an order on one port | RESERVE port 2 |

## Main rules

- A slot belongs to exactly one parent: a device or a card.
- A card is always in a slot, and a slot holds at most one card in service. Decommissioned cards keep their row, so a slot can also have older cards.
- A port can have only one active service at a time. Past assignments are kept as history.
- An order's service must belong to the customer on the order.
- Only a `NEW` order can have no service yet. `MODIFY` and `DISCONNECT` orders always name one.
- A `COMPLETED` order always has a completion time, and an `ACTIVE` or `SUSPENDED` service always has an activation date.
- Status values come from fixed lists, for example a port is `FREE`, `RESERVED` or `IN_USE`.

## Full entity relationship diagram

```mermaid
erDiagram
  DEVICE ||--o{ SLOT : "has slots"
  CARD ||--o{ SLOT : "has sub-slots"
  SLOT ||--o{ CARD : "holds, one in service"
  CARD ||--o{ PORT : has
  PORT ||--o{ SERVICE_PORT : "assigned to"
  SERVICE ||--o{ SERVICE_PORT : uses
  CUSTOMER ||--o{ SERVICE : owns
  CUSTOMER ||--o{ RESOURCE_ORDER : places
  SERVICE ||--o{ RESOURCE_ORDER : "changed by"
  RESOURCE_ORDER ||--|{ ORDER_ITEM : contains
  PORT ||--o{ ORDER_ITEM : "reserved or released"
  DEVICE {
    number device_id PK
    varchar hostname UK
    varchar device_role "COPPER_ACCESS_NODE, EDGE_CONCENTRATOR"
    varchar vendor
    varchar model
    varchar site_code
    varchar status
  }
  SLOT {
    number slot_id PK
    number device_id FK "null if on a card"
    number parent_card_id FK "null if on a device"
    number slot_number "unique per parent"
  }
  CARD {
    number card_id PK
    number slot_id FK "not null, one card in service per slot"
    varchar card_type
    varchar serial_number UK
    varchar status
  }
  PORT {
    number port_id PK
    number card_id FK
    number port_number "unique per card"
    varchar port_type "VDSL2, 1GE, 10GE, 100GE"
    varchar status
  }
  CUSTOMER {
    varchar customer_id PK "CA.nnn.nnn.nnn"
    varchar name
    varchar customer_type
  }
  SERVICE {
    number service_id PK
    varchar customer_id FK
    varchar service_type
    number bandwidth_mbps
    varchar status
    date activated_at "required if ACTIVE or SUSPENDED"
  }
  SERVICE_PORT {
    number service_port_id PK
    number service_id FK
    number port_id FK
    date assigned_from
    date assigned_to "null means active"
  }
  RESOURCE_ORDER {
    varchar order_id PK "RO.nnn.nnn.nnn"
    varchar customer_id FK
    number service_id FK "null only on NEW orders"
    varchar order_type
    varchar status
    timestamp created_at
    timestamp completed_at "required if COMPLETED"
  }
  ORDER_ITEM {
    number item_id PK
    varchar order_id FK
    number port_id FK
    varchar action
    varchar status
  }
```
