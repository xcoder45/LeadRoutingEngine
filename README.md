# High-Volume Territory & Capacity Lead Routing Engine

A production-grade Salesforce DX project that routes high volumes of leads to the
right sales rep in real time, enforces daily capacity, monitors SLA deadlines,
falls back to a queue when every rep is full, and gives sales operations a live
command center built with Lightning Web Components.

The engine is metadata-driven: routing rules live in Custom Metadata Types, so
operations can change territory priorities and SLA targets without a deployment.

---

## Table of contents

- [Why this exists](#why-this-exists)
- [Feature summary](#feature-summary)
- [Architecture](#architecture)
- [Routing algorithm](#routing-algorithm)
- [Concurrency model](#concurrency-model)
- [Data model](#data-model)
- [Metadata contract](#metadata-contract)
- [Apex components](#apex-components)
- [Lightning components](#lightning-components)
- [Security model](#security-model)
- [Installation](#installation)
- [Scheduling the background jobs](#scheduling-the-background-jobs)
- [Seed data](#seed-data)
- [Testing](#testing)
- [CI/CD](#cicd)
- [Operational runbook](#operational-runbook)
- [Design trade-offs](#design-trade-offs)
- [Interview talking points](#interview-talking-points)
- [Project structure](#project-structure)

---

## Why this exists

Most "round robin" lead routers break under real load:

- They assign leads one at a time, burning SOQL and DML statements.
- Two inbound integrations race each other and over-assign a rep.
- They ignore daily capacity, so top performers get buried.
- They provide no audit trail when a lead goes to the wrong desk.
- They silently drop leads when everyone is at capacity.

This project addresses each failure mode explicitly: bulk-safe Apex, row locks
around the capacity counter, deterministic weighted round-robin, an overflow
queue, SLA escalation, and a complete audit trail for every routing decision.

---

## Feature summary

- **Metadata-driven routing rules** in `Territory_Routing_Rule__mdt`, matched by
  region and industry, ordered by `Priority_Order__c` with a specificity tiebreak.
- **Bulk routing** of 200+ leads per transaction with zero SOQL or DML inside loops.
- **Concurrency-safe capacity** using a single `FOR UPDATE` query and an
  in-transaction counter, preventing over-assignment from parallel integrations.
- **Weighted round-robin**: lowest `Current_Assigned_Leads__c` first, then the
  oldest `Last_Assigned_Timestamp__c`, with a deterministic Id tiebreak.
- **Hard capacity ceilings** via `Max_Daily_Leads__c` and availability via
  `Is_Available__c` and `User.IsActive`.
- **Overflow queue** (`Unassigned_Overflow_Queue`) with `Routing_Status__c = 'Queued'`.
- **SLA deadlines** written from the matched rule, with a 30-minute default.
- **SLA escalation batch** that reclaims the original rep's capacity and re-routes
  or queues breached leads.
- **Nightly capacity reset** that zeroes counters and drains the queue automatically.
- **Audit trail** in `Lead_Routing_Audit__c` for every assignment, queue and escalation.
- **Lightning command center** with live capacity bars, availability toggles,
  KPI tiles, an audit feed, and a one-click overflow drain.
- **Lightning Message Service** channel so the capacity and audit components stay
  in sync without page refreshes.
- **Enterprise security**: user-mode SOQL, `Security.stripInaccessible()` and
  `AccessLevel.USER_MODE` DML at every boundary.

---

## Architecture

```mermaid
flowchart LR
    subgraph Entry points
        L[Lead created or reset to Unassigned] --> T[LeadTrigger]
        T --> TH[LeadTriggerHandler]
        TH --> FW[TriggerHandler framework<br/>bypass registry + recursion guard]
        FW --> S[LeadRoutingService]
        SLA[LeadSLAEscalationBatch<br/>scheduled every 15 min] --> S
        RESET[DailyCapacityResetSchedulable<br/>midnight] --> DRAIN[OverflowDrainBatch]
        DRAIN --> S
        UI[LWC Lead Routing Center] --> CTRL[RepCapacityController]
        CTRL --> DRAIN
    end

    subgraph Metadata and data
        RULES[(Territory_Routing_Rule__mdt)]
        CAP[(Sales_Rep_Capacity__c)]
        AUD[(Lead_Routing_Audit__c)]
        Q[(Unassigned_Overflow_Queue)]
        LMS[[LeadRoutingChannel]]
    end

    S -->|priority + specificity| RULES
    S -->|single FOR UPDATE query| CAP
    S -->|one audit row per decision| AUD
    S -->|no capacity available| Q
    UI <-->|capacity + drain events| LMS
    CTRL --> CAP
    CTRL --> AUD
```

### Request lifecycle

```mermaid
sequenceDiagram
    autonumber
    participant Int as Inbound system / user
    participant Trig as LeadTrigger
    participant Svc as LeadRoutingService
    participant Cap as Sales_Rep_Capacity__c
    participant Aud as Lead_Routing_Audit__c
    participant Q as Overflow queue
    participant Bg as Async jobs

    Int->>Trig: insert 200+ leads (USER_MODE)
    Trig->>Svc: routeNewLeads(leads)
    Svc->>Svc: load active CMDT rules
    Svc->>Cap: SELECT ... WITH USER_MODE FOR UPDATE
    Note over Cap: Rows locked for this transaction
    loop each lead
        Svc->>Svc: match rule, rank reps
        alt capacity available
            Svc->>Svc: increment in-memory load
        else everyone full or paused
            Svc->>Q: owner = queue, status = Queued
        end
    end
    Svc->>Cap: stripInaccessible + update USER_MODE
    Svc->>Aud: insert audit rows
    Note over Cap: Locks release on commit
    Bg->>Svc: escalate / drain batches reuse the same path
```

---

## Routing algorithm

### 1. Rule selection

Rules are queried once per transaction from `Territory_Routing_Rule__mdt` where
`Is_Active__c = true`. A rule matches a lead when:

- `Region__c` is blank or `Global` (wildcard), or equals the lead region.
- `Industry__c` is blank (wildcard), or equals the lead industry.

The winner is chosen by:

1. **Lowest `Priority_Order__c`** (1 is highest priority).
2. **Highest specificity**: an exact region match scores 2, an industry match 1.
3. **Developer name** ascending, for deterministic results.

If no rule matches, the engine still routes the lead using the global capacity
pool and applies a default 30-minute SLA. The audit row records `Default_Rule`.

### 2. Rep selection

All capacity rows for the involved regions and the global pool are loaded in a
single query with `FOR UPDATE`. The engine then:

1. Skips reps that are inactive, paused, at their daily cap, region-mismatched,
   or industry-mismatched.
2. Chooses the best remaining candidate by lowest `Current_Assigned_Leads__c`,
   then oldest `Last_Assigned_Timestamp__c`, then Id for determinism. The
   comparison is re-evaluated for every lead, so loads assigned earlier in the
   same batch are taken into account.
3. Increments the chosen candidate's in-memory load so later leads in the same
   batch see the updated count.

This produces a fair weighted round-robin without issuing a query per lead.

### 3. Overflow

When no rep is viable the lead is owned by `Unassigned_Overflow_Queue`, gets
`Routing_Status__c = 'Queued'`, loses `Assigned_At__c`, and receives an audit row
with `Queued_Capacity_Full`. The queue is drained:

- automatically after the nightly capacity reset, and
- on demand from the command center or `RepCapacityController.runOverflowDrainNow()`.

### 4. SLA escalation

`LeadSLAEscalationBatch` finds leads that are `Assigned`, still
`Open - Not Contacted`, and past `SLA_Deadline__c`. For each lead it:

1. Decrements the current rep's counter (freeing a slot).
2. Selects a **different** available rep.
3. Sets `Routing_Status__c = 'Escalated'` and resets the SLA clock, or queues the
   lead if no other rep can take it.
4. Writes an `Escalated_SLA_Breach` audit row.

---

## Concurrency model

The critical invariant is:

> `Current_Assigned_Leads__c` must never exceed `Max_Daily_Leads__c`, even when
> multiple integrations insert leads at the same time.

The engine enforces it with a single locking query per transaction:

```sql
SELECT Id, Sales_Rep__c, Current_Assigned_Leads__c, Max_Daily_Leads__c
FROM Sales_Rep_Capacity__c
WHERE Region__c IN :regions OR Region__c = 'Global'
WITH USER_MODE
FOR UPDATE
```

Key details:

- `FOR UPDATE` cannot be combined with `ORDER BY` in SOQL. Ordering is therefore
  done in Apex with a `Comparable` wrapper.
- All relevant capacity rows are locked in **one** statement, which minimises the
  deadlock window between concurrent transactions.
- The counter is mutated in memory during the batch and persisted once, so a
  200-lead transaction uses a constant number of DML statements.
- The trigger framework's per-handler recursion guard prevents the routing DML
  from re-entering itself.
- Re-routing a queued lead goes through the same locking path, so the queue drain
  cannot over-assign either.

```mermaid
flowchart TD
    A[Begin routing transaction] --> B[Load active CMDT rules]
    B --> C[Single SOQL: matching capacities WITH USER_MODE FOR UPDATE]
    C --> D[Rank candidates per lead in Apex<br/>load ASC, last assigned ASC, Id ASC]
    D --> E{Next lead}
    E --> F[Find best rule: priority, specificity, name]
    F --> G{Viable rep?<br/>active, available, under cap, region/industry match}
    G -- yes --> H[Increment load, set owner, status, SLA]
    G -- no --> I[Owner = queue, status = Queued]
    H --> J[Next lead]
    I --> J
    J -- more leads --> E
    J -- done --> K[stripInaccessible + update capacities and leads<br/>AccessLevel.USER_MODE]
    K --> L[Insert audit rows]
    L --> M[Commit: locks released]
```

---

## Data model

### `Sales_Rep_Capacity__c`

| Field | Type | Purpose |
| --- | --- | --- |
| `Sales_Rep__c` | Lookup(User) | The rep who owns the lane. |
| `Region__c` | Picklist | North, South, East, West, Global. |
| `Industry_Specialty__c` | Picklist | Optional specialty; blank means any industry. |
| `Max_Daily_Leads__c` | Number(18,0) | Hard daily ceiling. |
| `Current_Assigned_Leads__c` | Number(18,0) | Live counter, reset nightly. |
| `Is_Available__c` | Checkbox | Manual pause switch. |
| `Last_Assigned_Timestamp__c` | DateTime | Fairness tiebreak. |

### `Lead_Routing_Audit__c`

| Field | Type | Purpose |
| --- | --- | --- |
| `Lead__c` | Lookup(Lead) | Lead that was routed. |
| `Assigned_Rep__c` | Lookup(User) | Winning rep, empty when queued. |
| `Routing_Rule_Applied__c` | Text(100) | CMDT rule used, or `Default_Rule`. |
| `Routing_Status__c` | Picklist | `Assigned`, `Queued_Capacity_Full`, `Escalated_SLA_Breach`. |
| `Processing_Time_Ms__c` | Number(18,0) | Batch processing latency. |

### Lead fields

| Field | Type | Purpose |
| --- | --- | --- |
| `Region__c` | Picklist | Territory used for matching; blank defaults to Global. |
| `Routing_Status__c` | Picklist | Unassigned, Assigned, Queued, Escalated. |
| `SLA_Deadline__c` | DateTime | Deadline derived from the matched rule. |
| `Assigned_At__c` | DateTime | Timestamp of the last assignment. |

---

## Metadata contract

`Territory_Routing_Rule__mdt` fields:

| Field | Type | Notes |
| --- | --- | --- |
| `Region__c` | Text(50) | Blank or `Global` acts as a wildcard. |
| `Industry__c` | Text(50) | Blank acts as a wildcard. |
| `Priority_Order__c` | Number(18,0) | Lower is evaluated first. |
| `SLA_Minutes__c` | Number(18,0) | Defaults to 30 when blank or non-positive. |
| `Is_Active__c` | Checkbox | Inactive rules are filtered out before matching. |

Seeded records:

| Developer name | Region | Industry | Priority | SLA (minutes) |
| --- | --- | --- | --- | --- |
| `North_Tech` | North | Technology | 10 | 15 |
| `South_Finance` | South | Finance | 20 | 20 |
| `Global_Fallback` | Global | *(blank)* | 99 | 30 |

Operations can add a row for a new territory or industry without touching Apex.
Because CMDT is cached by the platform, rule reads are cheap even at high volume.

---

## Apex components

| Class | Responsibility |
| --- | --- |
| `TriggerHandler` | Context dispatch, per-handler recursion guard, bypass registry. |
| `LeadTriggerHandler` | Normalises defaults, routes new/reset leads, ignores unrelated updates. |
| `LeadRoutingService` | Metadata matching, locking, ranking, assignment, overflow, audit. |
| `LeadSLAEscalationBatch` | Batchable + Schedulable SLA breach detection and escalation. |
| `OverflowDrainBatch` | Batch drain of `Queued` leads through the same routing path. |
| `DailyCapacityResetSchedulable` | Zeroes counters, then enqueues the overflow drain. |
| `RepCapacityController` | `@AuraEnabled` boundary for the LWC suite. |

`LeadTrigger` is a one-line trigger:

```apex
trigger LeadTrigger on Lead (before insert, before update, after insert, after update) {
    new LeadTriggerHandler().run();
}
```

The framework also supports operational bypass:

```apex
TriggerHandler.bypass(LeadTriggerHandler.HANDLER_NAME);
// data load, migration or integration work
TriggerHandler.clearBypass(LeadTriggerHandler.HANDLER_NAME);
```

---

## Lightning components

### `repCapacityManager`

- Region filter driven by a combobox.
- Live capacity bars per rep with utilization percentage.
- Region and industry badges, plus a paused / available indicator.
- Availability toggle and numeric max-capacity input, both persisted through
  `RepCapacityController.updateRepCapacity`.
- Publishes `CAPACITY_UPDATED` and `REGION_FILTER_CHANGED` on the
  `LeadRoutingChannel__c` message channel (metadata file
  `LeadRoutingChannel.messageChannel-meta.xml`).

### `routingAuditFeed`

- KPI tiles: **Assigned Today**, **Queued Overflow**, **SLA Breaches**.
- Recent audit rows in a datatable with rule, rep, status and latency.
- **Run Overflow Drain Now** button that starts `OverflowDrainBatch` and refreshes
  the feed after the job completes.
- Subscribes to capacity and drain events so the page stays current.

Both components are exposed on `lightning__AppPage` and `lightning__HomePage` and
are placed on the **Lead Routing Command Center** app page (two-column layout),
reachable from the **Lead Routing Center** tab.

---

## Security model

- Every data query uses `WITH USER_MODE`; every DML uses `AccessLevel.USER_MODE`.
  Records are passed through `Security.stripInaccessible()` before update/insert,
  so inaccessible fields are dropped instead of raising errors.
- Two infrastructure reads are deliberately narrower than the rest:
  - Routing rules come from `Territory_Routing_Rule__mdt.getAll()`. Custom
    metadata is configuration and has no CRUD/FLS surface, so a SOQL query adds
    nothing except exposure to the restricted `__mdt` query grammar.
  - The overflow queue is resolved with a single `WITH SYSTEM_MODE` lookup on
    `Group`. Queue discovery is platform infrastructure, not user data, and must
    work even when the caller inserting the lead cannot see the queue record.
- Access modes are always explicit, so behaviour does not depend on an org's
  default API access mode or on a future platform default change.
- `TriggerHandler` runs `with sharing`; the service and controller do too.
- `Lead_Routing_Admin` grants:

| Object | Read | Create | Edit | Delete | View All | Modify All |
| --- | --- | --- | --- | --- | --- | --- |
| `Lead` | yes | yes | yes | no | yes | yes |
| `Sales_Rep_Capacity__c` | yes | yes | yes | yes | yes | yes |
| `Lead_Routing_Audit__c` | yes | yes | yes | yes | yes | yes |

- Field-level security is granted for all custom fields and CMDT access is enabled;
  the rep's `User.IsActive` flag is checked during candidate selection.
- Owner reassignment with user-mode DML requires **Transfer Leads**, so the admin
  permission set grants `TransferAnyLead` together with Modify All on Lead.
  Routing integrations that use a dedicated user should be given the same
  permissions.

> Runtime permissions: because routing runs in the caller's user mode, every user
> or integration identity that inserts or resets a Lead must hold
> `Lead_Routing_Admin` (or an equivalent permission set). Grant it to the sales
> users who create leads and to the integration user behind web-to-lead or
> marketing sync. Do not run lead capture as the unauthenticated Sites guest: a
> guest cannot be granted capacity or transfer access, so insert leads through an
> authenticated integration instead.

> Deploy order note: assign `Lead_Routing_Admin` before running the seed script
> or scheduling jobs, otherwise user-mode DML can be rejected for FLS.
> Test execution runs as an administrator and is unaffected.

---

## Installation

### Prerequisites

- Salesforce CLI (`sf`) v2
- Node.js 18+ (Node 22 is used in CI)
- A dev, scratch, or sandbox org with API version 68.0 support
- Permission to create users if you will run the Apex tests locally

### Deploy

```bash
# Authenticate
sf org login web --alias routing-dev --set-default

# Validate without deploying
sf project deploy validate \
  --source-dir force-app \
  --target-org routing-dev \
  --test-level RunLocalTests \
  --wait 60

# Deploy
sf project deploy start \
  --source-dir force-app \
  --target-org routing-dev \
  --wait 60

# Grant access
sf org assign permset --name Lead_Routing_Admin --target-org routing-dev
```

### Open the command center

1. Open the **Lead Routing Center** tab.
2. Create a few `Sales_Rep_Capacity__c` records (or run the seed script below).
3. Insert leads with `Region__c` and `Industry` populated.
4. Watch the capacity bars move and the audit feed populate.

---

## Scheduling the background jobs

You can schedule from **Setup → Apex Classes → Schedule Apex**, or run:

```apex
// Salesforce requires integer seconds/minutes, so run four jobs at :00/:15/:30/:45
for (Integer minute : new List<Integer>{ 0, 15, 30, 45 }) {
    System.schedule(
        'Lead SLA Escalation (' + String.valueOf(minute).leftPad(2, '0') + ' min)',
        '0 ' + minute + ' * * * ?',
        new LeadSLAEscalationBatch()
    );
}

System.schedule(
    'Daily Capacity Reset (midnight)',
    '0 0 0 * * ?',
    new DailyCapacityResetSchedulable()
);
```

The daily reset runs at midnight in the scheduling user's time zone. The reset
zeroes every counter and immediately enqueues `OverflowDrainBatch`, so queued
leads get another chance as soon as capacity is available.

### Deploying while jobs are scheduled

Salesforce blocks Apex class deployments while schedulable or batch jobs that
reference those classes are pending. A deploy can therefore fail with
`This Apex class has asynchronous Apex jobs (e.g. batch, schedulable, or
queueable jobs) pending or in progress`.

Either enable **Setup → Deployment Settings → Allow deployments of components
when corresponding Apex jobs are pending or in progress**, or run the
unschedule/deploy/reschedule cycle:

```bash
sf apex run --file scripts/apex/unscheduleRoutingJobs.apex --target-org routing-dev
sf project deploy start --source-dir force-app --target-org routing-dev --wait 20
sf apex run --file scripts/apex/seedRoutingData.apex --target-org routing-dev
```

The seed script is idempotent for capacity lanes, sample leads and scheduled
jobs, so re-running it only restores what is missing.

---

## Seed data

```bash
sf apex run --file scripts/apex/seedRoutingData.apex --target-org routing-dev
```

The script is idempotent for capacity lanes: it skips reps that already have a
lane, inserts 24 sample leads across regions and industries, prints a routing
summary, and schedules both background jobs if they are not already scheduled.

Example output:

```
Seeded 4 capacity lane(s).
Inserted 24 sample lead(s).
Assigned today: 24
Queued overflow: 0
Audit rows: 24
```

---

## Testing

`LeadRoutingEngineTest` covers:

1. Bulk routing of 200 leads with exact round-robin distribution.
2. Capacity cap enforcement and overflow queue assignment.
3. Inactive and unavailable rep exclusion.
4. CMDT rule selection, SLA calculation, default fallback and cross-region fallback.
5. SLA escalation to another rep.
6. SLA escalation to the queue when no alternate rep exists.
7. Nightly reset followed by automatic queue drain.
8. Drain staying queued when capacity remains full.
9. Controller reads, writes, validation errors and on-demand drain.
10. Trigger bypass and manual re-route after a status reset.
11. Seeded metadata contract and blank-region defaulting.
12. Rule resolution ties, null priorities and blank developer names.
13. Capacity edge cases, null defaults and escalation decrement fallbacks.
14. Controller defensive branches (missing rows, sparse records, audits).
15. Trigger framework base hooks and default handler naming.

Run everything locally:

```bash
sf apex run test \
  --target-org routing-dev \
  --test-level RunLocalTests \
  --code-coverage \
  --result-format human \
  --wait 60
```

The suite is designed to exceed 90% org-wide coverage. The current run executes
17 tests with 100% pass rate and 95% org-wide coverage. Assertions are behavioural
(owner, status, counters, audit rows, SLA windows) rather than implementation
coupled.

---

## CI/CD

`.github/workflows/ci.yml` runs on pushes and pull requests:

1. Installs Node.js 22 and the Salesforce CLI.
2. Authenticates with the `SFDX_AUTH_URL` repository secret.
3. Runs `sf project deploy validate` (metadata validation).
4. Deploys the source.
5. Runs `sf apex run test --test-level RunLocalTests --code-coverage`.
6. Assigns the `Lead_Routing_Admin` permission set.

### Required repository secret

| Secret | Value |
| --- | --- |
| `SFDX_AUTH_URL` | Output of `sf org display --verbose --json` → `sfdxAuthUrl`, or a fresh `sf org login sfdx-url` URL. |

Generate it with:

```bash
sf org display --target-org routing-dev --verbose --json
```

Treat the auth URL as a password. Rotate it when a CI runner or contributor
leaves the team.

---

## Operational runbook

**Queue is growing**

1. Open the command center and check the **Queued Overflow** KPI.
2. Filter capacities by the affected region.
3. Raise `Max_Daily_Leads__c` or re-enable paused reps.
4. Press **Run Overflow Drain Now**; the feed refreshes after the batch commits.

**A rep is over capacity**

- The counter and audit feed show the exact assignment time and rule.
- Reduce their max only if it is still greater than the current load; the
  controller rejects reductions that would strand assigned leads.
- Reassign specific leads manually and let the counter adjust on the next reset.

**SLA escalation is noisy**

- Inspect `Lead_Routing_Audit__c` for `Escalated_SLA_Breach` rows.
- Confirm reps are marking leads as contacted; the batch only looks at
  `Status = 'Open - Not Contacted'`.
- Adjust `SLA_Minutes__c` on the relevant CMDT rule.

**Nightly reset did not run**

- Check **Setup → Scheduled Jobs** for `Daily Capacity Reset (midnight)`.
- Verify the scheduling user is active and has Apex access.
- Re-run the seed script; it schedules missing jobs without duplicating others.

**Routing is not happening at all**

- Confirm the lead's `Routing_Status__c` is blank or `Unassigned`.
- Confirm the lead did not bypass the handler during a data load.
- Confirm the lead's region/industry matches at least one active CMDT rule, or
  rely on the global fallback.
- Check that `Unassigned_Overflow_Queue` exists and supports Lead.

---

## Design trade-offs

| Decision | Trade-off |
| --- | --- |
| `FOR UPDATE` on capacity rows | Serialises writers for the same region, which is the price of correctness; reads stay fast and the lock window is short. |
| Counters on `Sales_Rep_Capacity__c` | O(1) capacity checks; the trade-off is a nightly reset and the need to keep manual reassignments honest. |
| CMDT for rules | No deployment needed for ops changes; the trade-off is that rule history is not versioned in Git unless records are managed as metadata. |
| Recursion guard | Prevents trigger loops; the trade-off is that deliberate re-routing must set `Routing_Status__c = 'Unassigned'` rather than relying on a second update. |
| Queue fallback | No lead is ever dropped; the trade-off is that the queue must be monitored and drained. |
| Batch size 200 | Predictable governor usage; the trade-off is more transactions for very large backlogs, which is acceptable because each batch is independent. |

---

## Interview talking points

**"How do you stop two integrations from over-assigning the same rep?"**

A single `FOR UPDATE` query locks every capacity row that could serve the batch.
Competing transactions block on those rows, then read the committed counter and
re-rank. Because the increment and the lead update commit together, the invariant
`current < max` holds even under concurrency. Locks are acquired once, in one
statement, to keep deadlock risk low.

**"How does this scale to 100k leads a day?"**

The hot path is O(rules + capacities) queries per transaction, not per lead.
Rules come from CMDT (platform-cached), capacities are one indexed query, and
all writes are bulk DML. Large backlogs are handled by independent batches of
200, so throughput scales horizontally across batch chunks.

**"Why not just use Lead Assignment Rules?"**

Assignment rules cannot see live per-rep counters, cannot lock rows, and cannot
write a decision audit row with rule specificity and latency. They also cannot
fall back to a queue based on real-time capacity. The engine augments the
platform rather than replacing it.

**"How do you keep the counter honest?"**

All routing paths (real-time trigger, escalation batch, overflow drain) go through
the same service method, so there is one place that mutates the counter. The
nightly reset is the reconciliation point. Manual reassignments are visible in
the audit feed and can be corrected by lowering the max or resetting the lane.

**"What happens when every rep is full?"**

The lead is assigned to `Unassigned_Overflow_Queue` with `Queued` status and an
audit row explaining why. It is retried after the nightly reset, on demand from
the command center, or by the drain batch. No lead is lost or silently assigned
to an inactive rep.

**"How is security handled?"**

User-mode SOQL and DML, `stripInaccessible` before every write, `with sharing`
classes, and a least-privilege permission set. The admin set grants Modify All on
Lead specifically so owner reassignment works through user-mode DML.

**"How do you test concurrency without a real race?"**

The tests verify the observable contract: exact distribution under bulk load,
hard caps, exclusion of inactive/paused reps, queue fallback, escalation, and
counter reconciliation after reset. Concurrency itself is enforced by the row
lock; the invariant is asserted at every boundary rather than trying to reproduce
a non-deterministic race in a unit test.

---

## Project structure

```
force-app/main/default/
├── classes/
│   ├── TriggerHandler.cls
│   ├── LeadTriggerHandler.cls
│   ├── LeadRoutingService.cls
│   ├── LeadSLAEscalationBatch.cls
│   ├── OverflowDrainBatch.cls
│   ├── DailyCapacityResetSchedulable.cls
│   ├── RepCapacityController.cls
│   └── LeadRoutingEngineTest.cls
├── triggers/
│   └── LeadTrigger.trigger
├── lwc/
│   ├── repCapacityManager/
│   └── routingAuditFeed/
├── messageChannels/
│   └── LeadRoutingChannel.messageChannel-meta.xml
├── objects/
│   ├── Lead/fields/...
│   ├── Sales_Rep_Capacity__c/...
│   ├── Lead_Routing_Audit__c/...
│   └── Territory_Routing_Rule__mdt/...
├── customMetadata/
│   ├── Territory_Routing_Rule.North_Tech.md-meta.xml
│   ├── Territory_Routing_Rule.South_Finance.md-meta.xml
│   └── Territory_Routing_Rule.Global_Fallback.md-meta.xml
├── flexipages/
│   └── Lead_Routing_Command_Center.flexipage-meta.xml
├── tabs/
│   └── Lead_Routing_Center.tab-meta.xml
├── permissionsets/
│   └── Lead_Routing_Admin.permissionset-meta.xml
└── queues/
    └── Unassigned_Overflow_Queue.queue-meta.xml

scripts/apex/seedRoutingData.apex
scripts/apex/unscheduleRoutingJobs.apex
.github/workflows/ci.yml
```

---

## Roadmap

- Add a `Routing_Decision__e` platform event for external observability.
- Add a `Lead_Routing_Audit__c` retention batch (audit rows grow quickly).
- Add a capacity forecast dashboard using `Last_Assigned_Timestamp__c` trends.
- Replace the nightly reset with per-shift capacity windows.
- Add negative-path integration tests against a scratch org in CI.

---

Built as a reference implementation for high-volume, metadata-driven Salesforce
lead routing: bulk-safe, concurrency-safe, auditable and operations-friendly.
