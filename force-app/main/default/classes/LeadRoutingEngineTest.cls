@IsTest
private class LeadRoutingEngineTest {
    private static final String OPEN_NOT_CONTACTED = 'Open - Not Contacted';
    private static Integer userSequence = 0;

    @TestSetup
    static void setupData() {
        Profile standardUserProfile = [
            SELECT Id
            FROM Profile
            WHERE Name = 'Standard User'
            LIMIT 1
        ];

        List<User> reps = new List<User>();
        for (Integer i = 0; i < 6; i++) {
            reps.add(buildUser(standardUserProfile.Id, 'r' + i));
        }
        User inactiveRep = buildUser(standardUserProfile.Id, 'inactive');
        inactiveRep.IsActive = false;
        reps.add(inactiveRep);
        insert reps;

        List<Sales_Rep_Capacity__c> capacities = new List<Sales_Rep_Capacity__c>();
        for (Integer i = 0; i < 4; i++) {
            capacities.add(
                new Sales_Rep_Capacity__c(
                    Sales_Rep__c = reps[i].Id,
                    Region__c = 'North',
                    Industry_Specialty__c = 'Technology',
                    Max_Daily_Leads__c = 50,
                    Current_Assigned_Leads__c = 0,
                    Is_Available__c = true
                )
            );
        }
        capacities.add(
            new Sales_Rep_Capacity__c(
                Sales_Rep__c = reps[4].Id,
                Region__c = 'South',
                Industry_Specialty__c = 'Finance',
                Max_Daily_Leads__c = 10,
                Current_Assigned_Leads__c = 0,
                Is_Available__c = true
            )
        );
        capacities.add(
            new Sales_Rep_Capacity__c(
                Sales_Rep__c = reps[5].Id,
                Region__c = 'Global',
                Max_Daily_Leads__c = 20,
                Current_Assigned_Leads__c = 0,
                Is_Available__c = true
            )
        );
        insert capacities;
    }

    // ------------------------------------------------------------------
    // 1. Bulk routing and weighted round-robin distribution
    // ------------------------------------------------------------------
    @IsTest
    static void routesTwoHundredLeadsInBulk() {
        disableNonNorthCapacities();
        List<Sales_Rep_Capacity__c> northCapacities = getNorthCapacities();
        System.assertEquals(4, northCapacities.size(), 'Expected four North rep lanes.');

        Set<Id> repIds = new Set<Id>();
        for (Sales_Rep_Capacity__c capacity : northCapacities) {
            repIds.add(capacity.Sales_Rep__c);
        }

        List<Lead> leads = new List<Lead>();
        for (Integer i = 0; i < 200; i++) {
            leads.add(buildLead('North', 'Technology', i));
        }

        Test.startTest();
        insert leads;
        Test.stopTest();

        Set<Id> leadIds = new Set<Id>();
        for (Lead leadRecord : leads) {
            leadIds.add(leadRecord.Id);
        }

        List<Lead> routed = [
            SELECT Id, OwnerId, Routing_Status__c, SLA_Deadline__c, Assigned_At__c
            FROM Lead
            WHERE Id IN :leadIds
        ];
        System.assertEquals(200, routed.size(), 'All leads should be persisted.');

        for (Lead leadRecord : routed) {
            System.assertEquals('Assigned', leadRecord.Routing_Status__c);
            System.assert(repIds.contains(leadRecord.OwnerId), 'Owner must be a North rep.');
            System.assertNotEquals(null, leadRecord.SLA_Deadline__c);
            System.assertNotEquals(null, leadRecord.Assigned_At__c);
        }

        List<Sales_Rep_Capacity__c> updatedCapacities = [
            SELECT Id, Current_Assigned_Leads__c
            FROM Sales_Rep_Capacity__c
            WHERE Sales_Rep__c IN :repIds
        ];
        Integer totalAssigned = 0;
        for (Sales_Rep_Capacity__c capacity : updatedCapacities) {
            System.assertEquals(
                50,
                capacity.Current_Assigned_Leads__c.intValue(),
                'Round-robin should spread 200 leads evenly across four reps.'
            );
            totalAssigned += capacity.Current_Assigned_Leads__c.intValue();
        }
        System.assertEquals(200, totalAssigned);

        Integer auditCount = [
            SELECT COUNT()
            FROM Lead_Routing_Audit__c
            WHERE Lead__c IN :leadIds AND Routing_Status__c = 'Assigned'
        ];
        System.assertEquals(200, auditCount, 'One audit row per routed lead.');

        DateTime expectedMin = System.now().addMinutes(14);
        DateTime expectedMax = System.now().addMinutes(16);
        System.assert(routed[0].SLA_Deadline__c >= expectedMin);
        System.assert(routed[0].SLA_Deadline__c <= expectedMax);
    }

    // ------------------------------------------------------------------
    // 2. Capacity cap enforcement and overflow routing
    // ------------------------------------------------------------------
    @IsTest
    static void routesOverflowToQueueWhenAllRepsAreFull() {
        disableNonNorthCapacities();
        List<Sales_Rep_Capacity__c> northCapacities = getNorthCapacities();
        for (Sales_Rep_Capacity__c capacity : northCapacities) {
            capacity.Max_Daily_Leads__c = capacity.Current_Assigned_Leads__c;
        }
        update northCapacities;

        Id queueId = getQueueId();
        System.assertNotEquals(null, queueId, 'Overflow queue must exist in the org.');

        List<Lead> leads = new List<Lead>();
        for (Integer i = 0; i < 5; i++) {
            leads.add(buildLead('North', 'Technology', i));
        }

        Test.startTest();
        insert leads;
        Test.stopTest();

        Set<Id> leadIds = new Set<Id>();
        for (Lead leadRecord : leads) {
            leadIds.add(leadRecord.Id);
        }

        List<Lead> queued = [
            SELECT Id, OwnerId, Routing_Status__c, Assigned_At__c
            FROM Lead
            WHERE Id IN :leadIds
        ];
        for (Lead leadRecord : queued) {
            System.assertEquals('Queued', leadRecord.Routing_Status__c);
            System.assertEquals(queueId, leadRecord.OwnerId);
            System.assertEquals(null, leadRecord.Assigned_At__c);
        }

        Integer queueAudits = [
            SELECT COUNT()
            FROM Lead_Routing_Audit__c
            WHERE Lead__c IN :leadIds AND Routing_Status__c = 'Queued_Capacity_Full'
        ];
        System.assertEquals(5, queueAudits);
    }

    // ------------------------------------------------------------------
    // 3. Inactive and unavailable rep exclusion
    // ------------------------------------------------------------------
    @IsTest
    static void excludesUnavailableAndInactiveReps() {
        disableNonNorthCapacities();
        List<Sales_Rep_Capacity__c> northCapacities = getNorthCapacities();

        for (Integer i = 0; i < northCapacities.size(); i++) {
            if (i < northCapacities.size() - 1) {
                northCapacities[i].Is_Available__c = false;
            } else {
                northCapacities[i].Is_Available__c = true;
                northCapacities[i].Max_Daily_Leads__c = 10;
            }
        }
        update northCapacities;

        User inactiveRep = [
            SELECT Id
            FROM User
            WHERE Alias = 'inactive' AND IsActive = false
            LIMIT 1
        ];

        Sales_Rep_Capacity__c inactiveCapacity = new Sales_Rep_Capacity__c(
            Sales_Rep__c = inactiveRep.Id,
            Region__c = 'North',
            Industry_Specialty__c = 'Technology',
            Max_Daily_Leads__c = 100,
            Current_Assigned_Leads__c = 0,
            Is_Available__c = true
        );
        insert inactiveCapacity;

        Sales_Rep_Capacity__c onlyAvailable = northCapacities[northCapacities.size() - 1];

        List<Lead> leads = new List<Lead>();
        for (Integer i = 0; i < 3; i++) {
            leads.add(buildLead('North', 'Technology', i));
        }
        insert leads;

        Set<Id> leadIds = new Set<Id>();
        for (Lead leadRecord : leads) {
            leadIds.add(leadRecord.Id);
        }

        for (Lead leadRecord : [
            SELECT Id, OwnerId, Routing_Status__c
            FROM Lead
            WHERE Id IN :leadIds
        ]) {
            System.assertEquals('Assigned', leadRecord.Routing_Status__c);
            System.assertEquals(onlyAvailable.Sales_Rep__c, leadRecord.OwnerId);
            System.assertNotEquals(inactiveRep.Id, leadRecord.OwnerId);
        }

        onlyAvailable.Is_Available__c = false;
        onlyAvailable.Max_Daily_Leads__c = 0;
        update onlyAvailable;

        List<Lead> overflowLeads = new List<Lead>();
        for (Integer i = 10; i < 12; i++) {
            overflowLeads.add(buildLead('North', 'Technology', i));
        }
        insert overflowLeads;

        Set<Id> overflowIds = new Set<Id>();
        for (Lead leadRecord : overflowLeads) {
            overflowIds.add(leadRecord.Id);
        }
        for (Lead leadRecord : [
            SELECT Id, Routing_Status__c, OwnerId
            FROM Lead
            WHERE Id IN :overflowIds
        ]) {
            System.assertEquals('Queued', leadRecord.Routing_Status__c);
        }
    }

    // ------------------------------------------------------------------
    // 4. Metadata rule selection, SLA calculation and default fallback
    // ------------------------------------------------------------------
    @IsTest
    static void appliesMetadataRulesAndDefaultSla() {
        Lead northLead = buildLead('North', 'Technology', 1);
        Lead southLead = buildLead('South', 'Finance', 2);
        Lead globalLead = buildLead('Global', 'Retail', 3);

        Test.startTest();
        insert new List<Lead>{ northLead, southLead, globalLead };
        Test.stopTest();

        Map<Id, Lead> insertedById = new Map<Id, Lead>{
            northLead.Id => northLead,
            southLead.Id => southLead,
            globalLead.Id => globalLead
        };

        Map<Id, Lead> refreshed = new Map<Id, Lead>([
            SELECT Id, Routing_Status__c, SLA_Deadline__c
            FROM Lead
            WHERE Id IN :insertedById.keySet()
        ]);

        DateTime now = System.now();
        assertSlaWindow(refreshed.get(northLead.Id).SLA_Deadline__c, 15, now);
        assertSlaWindow(refreshed.get(southLead.Id).SLA_Deadline__c, 20, now);
        assertSlaWindow(refreshed.get(globalLead.Id).SLA_Deadline__c, 30, now);

        Map<Id, String> rulesApplied = new Map<Id, String>();
        for (Lead_Routing_Audit__c audit : [
            SELECT Lead__c, Routing_Rule_Applied__c
            FROM Lead_Routing_Audit__c
            WHERE Lead__c IN :insertedById.keySet()
        ]) {
            rulesApplied.put(audit.Lead__c, audit.Routing_Rule_Applied__c);
        }
        System.assertEquals('North_Tech', rulesApplied.get(northLead.Id));
        System.assertEquals('South_Finance', rulesApplied.get(southLead.Id));
        System.assertEquals('Global_Fallback', rulesApplied.get(globalLead.Id));

        LeadRoutingService.rulesOverride = new List<Territory_Routing_Rule__mdt>();
        Lead defaultLead = buildLead('North', 'Technology', 4);
        insert defaultLead;

        Lead defaultResult = [
            SELECT Id, Routing_Status__c, SLA_Deadline__c
            FROM Lead
            WHERE Id = :defaultLead.Id
        ];
        assertSlaWindow(defaultResult.SLA_Deadline__c, 30, System.now());

        Lead_Routing_Audit__c defaultAudit = [
            SELECT Routing_Rule_Applied__c
            FROM Lead_Routing_Audit__c
            WHERE Lead__c = :defaultLead.Id
            LIMIT 1
        ];
        System.assertEquals('Default_Rule', defaultAudit.Routing_Rule_Applied__c);
    }

    // ------------------------------------------------------------------
    // 5. SLA breach escalation to the next available rep
    // ------------------------------------------------------------------
    @IsTest
    static void escalatesSlaBreachedLeadToNextRep() {
        disableNonNorthCapacities();

        Lead breached = buildLead('North', 'Technology', 100);
        insert breached;

        Id originalOwner = [
            SELECT OwnerId
            FROM Lead
            WHERE Id = :breached.Id
        ].OwnerId;
        System.assertNotEquals(null, originalOwner, 'Lead should start assigned.');

        Lead toBreach = [
            SELECT Id, Region__c, Routing_Status__c, SLA_Deadline__c
            FROM Lead
            WHERE Id = :breached.Id
        ];
        toBreach.SLA_Deadline__c = System.now().addMinutes(-5);
        update toBreach;

        Test.startTest();
        Database.executeBatch(new LeadSLAEscalationBatch(), 200);
        Test.stopTest();

        Lead escalated = [
            SELECT OwnerId, Routing_Status__c, SLA_Deadline__c
            FROM Lead
            WHERE Id = :breached.Id
        ];
        System.assertEquals('Escalated', escalated.Routing_Status__c);
        System.assertNotEquals(
            originalOwner,
            escalated.OwnerId,
            'Escalation must move the lead to a different rep.'
        );
        System.assert(
            escalated.SLA_Deadline__c > System.now(),
            'Escalation should reset the SLA clock.'
        );

        List<Lead_Routing_Audit__c> escalationAudits = [
            SELECT Assigned_Rep__c, Routing_Status__c
            FROM Lead_Routing_Audit__c
            WHERE
                Lead__c = :breached.Id
                AND Routing_Status__c = 'Escalated_SLA_Breach'
            ORDER BY CreatedDate DESC
        ];
        System.assertEquals(
            1,
            escalationAudits.size(),
            'Escalation must write exactly one breach audit.'
        );
        System.assertEquals(escalated.OwnerId, escalationAudits[0].Assigned_Rep__c);
    }

    // ------------------------------------------------------------------
    // 6. SLA escalation falls back to the overflow queue
    // ------------------------------------------------------------------
    @IsTest
    static void queuesEscalatedLeadWhenNoAlternateRepExists() {
        disableNonNorthCapacities();

        Lead breached = buildLead('North', 'Technology', 110);
        insert breached;

        Id originalOwner = [
            SELECT OwnerId
            FROM Lead
            WHERE Id = :breached.Id
        ].OwnerId;

        List<Sales_Rep_Capacity__c> northCapacities = getNorthCapacities();
        for (Sales_Rep_Capacity__c capacity : northCapacities) {
            if (capacity.Sales_Rep__c != originalOwner) {
                capacity.Is_Available__c = false;
                capacity.Max_Daily_Leads__c = 0;
            }
        }
        update northCapacities;

        Lead toBreach = [
            SELECT Id, Region__c, Routing_Status__c, SLA_Deadline__c
            FROM Lead
            WHERE Id = :breached.Id
        ];
        toBreach.SLA_Deadline__c = System.now().addMinutes(-1);
        update toBreach;

        Test.startTest();
        new LeadSLAEscalationBatch().execute((SchedulableContext) null);
        Test.stopTest();

        Lead queued = [
            SELECT OwnerId, Routing_Status__c, Assigned_At__c
            FROM Lead
            WHERE Id = :breached.Id
        ];
        System.assertEquals('Queued', queued.Routing_Status__c);
        System.assertEquals(getQueueId(), queued.OwnerId);
        System.assertEquals(null, queued.Assigned_At__c);
    }

    // ------------------------------------------------------------------
    // 7. Midnight reset followed by an automatic overflow drain
    // ------------------------------------------------------------------
    @IsTest
    static void resetsDailyCapacityAndDrainsOverflowQueue() {
        disableNonNorthCapacities();

        List<Sales_Rep_Capacity__c> northCapacities = getNorthCapacities();
        for (Sales_Rep_Capacity__c capacity : northCapacities) {
            capacity.Max_Daily_Leads__c = 1;
        }
        update northCapacities;

        List<Lead> leads = new List<Lead>();
        for (Integer i = 0; i < 6; i++) {
            leads.add(buildLead('North', 'Technology', 200 + i));
        }
        insert leads;

        Set<Id> leadIds = new Set<Id>();
        for (Lead leadRecord : leads) {
            leadIds.add(leadRecord.Id);
        }

        Integer queuedBefore = [
            SELECT COUNT()
            FROM Lead
            WHERE Id IN :leadIds AND Routing_Status__c = 'Queued'
        ];
        System.assertEquals(2, queuedBefore, 'Four slots, six leads: two must queue.');

        Test.startTest();
        new DailyCapacityResetSchedulable().execute((SchedulableContext) null);
        Test.stopTest();

        Integer totalAssigned = 0;
        for (Sales_Rep_Capacity__c capacity : getNorthCapacities()) {
            totalAssigned += capacity.Current_Assigned_Leads__c == null
                ? 0
                : capacity.Current_Assigned_Leads__c.intValue();
        }
        System.assertEquals(
            2,
            totalAssigned,
            'Reset zeroes the counters and the drain re-assigns both queued leads.'
        );

        Integer queuedAfter = [
            SELECT COUNT()
            FROM Lead
            WHERE Id IN :leadIds AND Routing_Status__c = 'Queued'
        ];
        System.assertEquals(0, queuedAfter, 'The drain batch should empty the queue.');
    }

    // ------------------------------------------------------------------
    // 8. Drain leaves a lead queued when capacity is still full
    // ------------------------------------------------------------------
    @IsTest
    static void drainKeepsLeadQueuedWhenCapacityIsFull() {
        disableNonNorthCapacities();

        List<Sales_Rep_Capacity__c> northCapacities = getNorthCapacities();
        for (Sales_Rep_Capacity__c capacity : northCapacities) {
            capacity.Is_Available__c = false;
            capacity.Max_Daily_Leads__c = 0;
        }
        update northCapacities;

        Lead overflow = buildLead('North', 'Technology', 350);
        insert overflow;

        Lead queued = [
            SELECT Id, Region__c, Industry, Routing_Status__c, OwnerId, SLA_Deadline__c
            FROM Lead
            WHERE Id = :overflow.Id
        ];
        System.assertEquals('Queued', queued.Routing_Status__c);

        Test.startTest();
        LeadRoutingService.drainQueuedLeads(new List<Lead>{ queued });
        LeadRoutingService.routeNewLeads(new List<Lead>{ queued });
        LeadRoutingService.drainQueuedLeads(new List<Lead>());
        Test.stopTest();

        Lead stillQueued = [
            SELECT Routing_Status__c, OwnerId
            FROM Lead
            WHERE Id = :overflow.Id
        ];
        System.assertEquals('Queued', stillQueued.Routing_Status__c);
        System.assertEquals(getQueueId(), stillQueued.OwnerId);

        Integer audits = [
            SELECT COUNT()
            FROM Lead_Routing_Audit__c
            WHERE Lead__c = :overflow.Id
        ];
        System.assertEquals(1, audits, 'An unsuccessful drain must not write a duplicate audit.');
    }

    // ------------------------------------------------------------------
    // 9. LWC controller read and write boundary
    // ------------------------------------------------------------------
    @IsTest
    static void controllerServesCommandCenterData() {
        Lead routed = buildLead('North', 'Technology', 300);
        insert routed;

        Test.startTest();

        List<RepCapacityController.RepCapacityView> allCapacities =
            RepCapacityController.getRepCapacities('All');
        System.assertEquals(6, allCapacities.size());

        List<RepCapacityController.RepCapacityView> northCapacities =
            RepCapacityController.getRepCapacities('North');
        System.assertEquals(5, northCapacities.size(), 'Four North reps plus the Global lane.');

        RepCapacityController.KpiView kpi = RepCapacityController.getKpis();
        System.assert(kpi.assignedToday >= 1, 'The routed lead should be counted today.');
        System.assertNotEquals(null, kpi.generatedAt);

        List<RepCapacityController.AuditView> audits = RepCapacityController.getRecentAudits(5);
        System.assert(!audits.isEmpty(), 'Audit feed should contain the routing event.');
        System.assert(audits.size() <= 5);

        RepCapacityController.RepCapacityView target = northCapacities[0];
        RepCapacityController.updateRepCapacity(target.id, false, 5);

        Sales_Rep_Capacity__c updated = [
            SELECT Max_Daily_Leads__c, Is_Available__c
            FROM Sales_Rep_Capacity__c
            WHERE Id = :target.id
        ];
        System.assertEquals(5, updated.Max_Daily_Leads__c.intValue());
        System.assertEquals(false, updated.Is_Available__c);

        Id batchId = RepCapacityController.runOverflowDrainNow();
        System.assertNotEquals(null, batchId);

        Test.stopTest();
    }

    @IsTest
    static void controllerRejectsInvalidCapacityUpdates() {
        List<Sales_Rep_Capacity__c> northCapacities = getNorthCapacities();
        Id capacityId = northCapacities[0].Id;

        try {
            RepCapacityController.updateRepCapacity(null, true, 5);
            System.assert(false, 'A missing id must be rejected.');
        } catch (AuraHandledException expected) {
            System.assert(expected.getMessage().contains('id is required'));
        }

        try {
            RepCapacityController.updateRepCapacity(capacityId, true, -1);
            System.assert(false, 'A negative max must be rejected.');
        } catch (AuraHandledException expected) {
            System.assert(expected.getMessage().contains('between 0'));
        }

        Sales_Rep_Capacity__c current = [
            SELECT Id, Current_Assigned_Leads__c
            FROM Sales_Rep_Capacity__c
            WHERE Id = :capacityId
        ];
        current.Current_Assigned_Leads__c = 3;
        update current;

        try {
            RepCapacityController.updateRepCapacity(capacityId, true, 1);
            System.assert(false, 'Max below the current load must be rejected.');
        } catch (AuraHandledException expected) {
            System.assert(expected.getMessage().contains('currently assigned'));
        }

        RepCapacityController.updateRepCapacity(capacityId, true, 3);
        System.assertEquals(
            3,
            [
                SELECT Max_Daily_Leads__c
                FROM Sales_Rep_Capacity__c
                WHERE Id = :capacityId
            ].Max_Daily_Leads__c.intValue()
        );
    }

    // ------------------------------------------------------------------
    // 10. Trigger framework bypass and manual re-route
    // ------------------------------------------------------------------
    @IsTest
    static void supportsBypassAndManualReroute() {
        TriggerHandler.bypass('');
        TriggerHandler.clearBypass('');
        TriggerHandler.bypass(LeadTriggerHandler.HANDLER_NAME);

        Lead bypassed = buildLead('North', 'Technology', 400);
        bypassed.Routing_Status__c = 'Assigned';
        insert bypassed;

        Lead untouched = [
            SELECT Routing_Status__c, OwnerId
            FROM Lead
            WHERE Id = :bypassed.Id
        ];
        System.assertEquals(
            'Assigned',
            untouched.Routing_Status__c,
            'Bypass must skip routing and preserve the supplied status.'
        );
        System.assertEquals(
            0,
            [
                SELECT COUNT()
                FROM Lead_Routing_Audit__c
                WHERE Lead__c = :bypassed.Id
            ]
        );

        TriggerHandler.clearBypass(LeadTriggerHandler.HANDLER_NAME);
        TriggerHandler.clearAllBypasses();
        TriggerHandler.reset();

        Lead rerouted = [
            SELECT Id, Region__c, Routing_Status__c, SLA_Deadline__c
            FROM Lead
            WHERE Id = :bypassed.Id
        ];
        rerouted.Routing_Status__c = 'Unassigned';
        update rerouted;

        Lead result = [
            SELECT Routing_Status__c, OwnerId
            FROM Lead
            WHERE Id = :bypassed.Id
        ];
        System.assertEquals('Assigned', result.Routing_Status__c);
        System.assertNotEquals(null, result.OwnerId);

        Integer audits = [
            SELECT COUNT()
            FROM Lead_Routing_Audit__c
            WHERE Lead__c = :bypassed.Id
        ];
        System.assertEquals(1, audits, 'Manual reset should route exactly once.');
    }

    // ------------------------------------------------------------------
    // 11. Metadata contract and region defaults
    // ------------------------------------------------------------------
    @IsTest
    static void validatesRoutingMetadataAndRegionDefaults() {
        List<Territory_Routing_Rule__mdt> rules =
            Territory_Routing_Rule__mdt.getAll().values();
        System.assert(
            rules.size() >= 3,
            'The three seeded routing rules must exist; extra rules are allowed.'
        );

        Map<String, Territory_Routing_Rule__mdt> byName =
            new Map<String, Territory_Routing_Rule__mdt>();
        for (Territory_Routing_Rule__mdt rule : rules) {
            byName.put(rule.DeveloperName, rule);
        }

        System.assert(byName.containsKey('North_Tech'));
        System.assert(byName.containsKey('South_Finance'));
        System.assert(byName.containsKey('Global_Fallback'));
        System.assertEquals(15, byName.get('North_Tech').SLA_Minutes__c.intValue());
        System.assertEquals(20, byName.get('South_Finance').SLA_Minutes__c.intValue());
        System.assertEquals(30, byName.get('Global_Fallback').SLA_Minutes__c.intValue());
        System.assertEquals(true, byName.get('Global_Fallback').Is_Active__c);

        LeadRoutingService.clearCaches();

        Lead noRegion = new Lead(
            LastName = 'No Region',
            Company = 'Acme Defaults',
            Status = OPEN_NOT_CONTACTED,
            Industry = 'Technology'
        );
        insert noRegion;

        Lead defaults = [
            SELECT Region__c, Routing_Status__c
            FROM Lead
            WHERE Id = :noRegion.Id
        ];
        System.assertEquals('Global', defaults.Region__c, 'Blank regions default to Global.');
        System.assertEquals('Assigned', defaults.Routing_Status__c);

        Lead crossRegion = buildLead('North', 'Finance', 500);
        insert crossRegion;

        Lead_Routing_Audit__c crossAudit = [
            SELECT Routing_Rule_Applied__c
            FROM Lead_Routing_Audit__c
            WHERE Lead__c = :crossRegion.Id
            LIMIT 1
        ];
        System.assertEquals(
            'Global_Fallback',
            crossAudit.Routing_Rule_Applied__c,
            'A North/Finance lead matches no regional rule and must fall back.'
        );
    }

    // ------------------------------------------------------------------
    // 12. Rule resolution edge cases (ties, null priorities, blank names)
    // ------------------------------------------------------------------
    @IsTest
    static void coversRuleResolutionEdgeCases() {
        disableNonNorthCapacities();

        TriggerHandler.bypass(LeadTriggerHandler.HANDLER_NAME);
        Lead northTech = buildLead('North', 'Technology', 600);
        Lead blankRegion = buildLead(null, 'Technology', 601);
        insert new List<Lead>{ northTech, blankRegion };
        TriggerHandler.clearAllBypasses();
        TriggerHandler.reset();

        blankRegion.Region__c = null;

        List<Territory_Routing_Rule__mdt> rules = new List<Territory_Routing_Rule__mdt>{
            new Territory_Routing_Rule__mdt(
                DeveloperName = 'North_Tech_A',
                Region__c = 'North',
                Industry__c = 'Technology',
                Priority_Order__c = 50,
                SLA_Minutes__c = 15,
                Is_Active__c = true
            ),
            new Territory_Routing_Rule__mdt(
                DeveloperName = 'Global_Null_Priority',
                Region__c = 'Global',
                Industry__c = null,
                Priority_Order__c = null,
                SLA_Minutes__c = 30,
                Is_Active__c = true
            ),
            new Territory_Routing_Rule__mdt(
                DeveloperName = 'Global_P60',
                Region__c = 'Global',
                Industry__c = null,
                Priority_Order__c = 60,
                SLA_Minutes__c = 30,
                Is_Active__c = true
            ),
            new Territory_Routing_Rule__mdt(
                DeveloperName = 'North_Wildcard',
                Region__c = 'North',
                Industry__c = null,
                Priority_Order__c = 50,
                SLA_Minutes__c = 15,
                Is_Active__c = true
            ),
            new Territory_Routing_Rule__mdt(
                DeveloperName = 'North_Tech_B',
                Region__c = 'North',
                Industry__c = 'Technology',
                Priority_Order__c = 50,
                SLA_Minutes__c = 15,
                Is_Active__c = true
            ),
            new Territory_Routing_Rule__mdt(
                DeveloperName = 'Global_Z',
                Region__c = 'Global',
                Industry__c = null,
                Priority_Order__c = 80,
                SLA_Minutes__c = 30,
                Is_Active__c = true
            ),
            new Territory_Routing_Rule__mdt(
                DeveloperName = 'Global_A',
                Region__c = 'Global',
                Industry__c = null,
                Priority_Order__c = 80,
                SLA_Minutes__c = 30,
                Is_Active__c = true
            )
        };
        LeadRoutingService.rulesOverride = rules;

        Test.startTest();
        LeadRoutingService.routeNewLeads(
            new List<Lead>{ null, new Lead(LastName = 'No Id'), northTech, blankRegion }
        );
        Test.stopTest();

        Set<Id> leadIds = new Set<Id>{ northTech.Id, blankRegion.Id };
        Map<Id, String> rulesApplied = new Map<Id, String>();
        for (Lead_Routing_Audit__c audit : [
            SELECT Lead__c, Routing_Rule_Applied__c
            FROM Lead_Routing_Audit__c
            WHERE Lead__c IN :leadIds
        ]) {
            rulesApplied.put(audit.Lead__c, audit.Routing_Rule_Applied__c);
        }
        System.assertEquals(
            'North_Tech_A',
            rulesApplied.get(northTech.Id),
            'Highest specificity on the same priority must win.'
        );
        System.assertEquals(
            'Global_P60',
            rulesApplied.get(blankRegion.Id),
            'A blank priority must sort behind a concrete priority.'
        );

        LeadRoutingService.rulesOverride = new List<Territory_Routing_Rule__mdt>{
            new Territory_Routing_Rule__mdt(
                DeveloperName = '',
                Region__c = 'Global',
                Industry__c = null,
                Priority_Order__c = 1,
                SLA_Minutes__c = 30,
                Is_Active__c = true
            )
        };
        Lead unnamed = buildLead('North', 'Technology', 602);
        insert unnamed;

        System.assertEquals(
            'Default_Rule',
            [
                SELECT Routing_Rule_Applied__c
                FROM Lead_Routing_Audit__c
                WHERE Lead__c = :unnamed.Id
                LIMIT 1
            ].Routing_Rule_Applied__c,
            'A blank developer name must fall back to the default rule label.'
        );
    }

    // ------------------------------------------------------------------
    // 13. Capacity edge cases and escalation decrement fallbacks
    // ------------------------------------------------------------------
    @IsTest
    static void coversCapacityAndEscalationEdgeCases() {
        disableNonNorthCapacities();
        List<Sales_Rep_Capacity__c> northCapacities = getNorthCapacities();
        Id fallbackRep = northCapacities[0].Sales_Rep__c;
        Id nullLoadRep = northCapacities[1].Sales_Rep__c;
        Id nullMaxRep = northCapacities[2].Sales_Rep__c;
        Id zeroLoadRep = northCapacities[3].Sales_Rep__c;

        List<Sales_Rep_Capacity__c> edgeCapacities = new List<Sales_Rep_Capacity__c>{
            // Present on the owner but neither region nor industry matches, so
            // only the fallback decrement loop can find it.
            new Sales_Rep_Capacity__c(
                Sales_Rep__c = fallbackRep,
                Region__c = 'Global',
                Industry_Specialty__c = 'Retail',
                Max_Daily_Leads__c = 20,
                Current_Assigned_Leads__c = 5,
                Is_Available__c = true
            ),
            // Null owner and null numeric defaults must be handled safely.
            new Sales_Rep_Capacity__c(
                Sales_Rep__c = null,
                Region__c = 'North',
                Industry_Specialty__c = 'Finance',
                Max_Daily_Leads__c = null,
                Current_Assigned_Leads__c = null,
                Is_Available__c = true
            ),
            new Sales_Rep_Capacity__c(
                Sales_Rep__c = nullLoadRep,
                Region__c = 'Global',
                Max_Daily_Leads__c = 10,
                Current_Assigned_Leads__c = null,
                Is_Available__c = true
            ),
            new Sales_Rep_Capacity__c(
                Sales_Rep__c = nullMaxRep,
                Region__c = 'Global',
                Max_Daily_Leads__c = null,
                Current_Assigned_Leads__c = 1,
                Is_Available__c = true
            )
        };
        insert edgeCapacities;

        TriggerHandler.bypass(LeadTriggerHandler.HANDLER_NAME);
        Lead fallbackOwned = buildLead('North', 'Finance', 700);
        fallbackOwned.OwnerId = fallbackRep;
        fallbackOwned.Routing_Status__c = 'Assigned';

        Lead nullLoadOwned = buildLead('North', 'Finance', 701);
        nullLoadOwned.OwnerId = nullLoadRep;
        nullLoadOwned.Routing_Status__c = 'Assigned';

        Lead zeroLoadOwned = buildLead('North', 'Finance', 702);
        zeroLoadOwned.OwnerId = zeroLoadRep;
        zeroLoadOwned.Routing_Status__c = 'Assigned';

        Lead ownerless = buildLead('North', 'Finance', 703);
        ownerless.Routing_Status__c = 'Assigned';

        Lead adminOwned = buildLead('North', 'Finance', 704);
        adminOwned.Routing_Status__c = 'Assigned';

        insert new List<Lead>{ fallbackOwned, nullLoadOwned, zeroLoadOwned, ownerless, adminOwned };
        TriggerHandler.clearAllBypasses();
        TriggerHandler.reset();

        ownerless.OwnerId = null;

        Test.startTest();
        LeadRoutingService.escalateLeads(
            new List<Lead>{ fallbackOwned, nullLoadOwned, zeroLoadOwned, ownerless, adminOwned }
        );
        Test.stopTest();

        Set<Id> leadIds = new Set<Id>{
            fallbackOwned.Id,
            nullLoadOwned.Id,
            zeroLoadOwned.Id,
            ownerless.Id,
            adminOwned.Id
        };
        Integer escalationAudits = [
            SELECT COUNT()
            FROM Lead_Routing_Audit__c
            WHERE
                Lead__c IN :leadIds
                AND Routing_Status__c = 'Escalated_SLA_Breach'
        ];
        System.assertEquals(
            5,
            escalationAudits,
            'Every escalated lead must be audited, including defensive paths.'
        );

        Sales_Rep_Capacity__c fallbackCapacity = [
            SELECT Current_Assigned_Leads__c
            FROM Sales_Rep_Capacity__c
            WHERE Sales_Rep__c = :fallbackRep AND Region__c = 'Global'
            LIMIT 1
        ];
        System.assertEquals(
            4,
            fallbackCapacity.Current_Assigned_Leads__c.intValue(),
            'Fallback decrement must free one unit of the owner load.'
        );
    }

    // ------------------------------------------------------------------
    // 14. Controller defensive branches
    // ------------------------------------------------------------------
    @IsTest
    static void coversControllerEdgeCases() {
        Sales_Rep_Capacity__c sparseCapacity = new Sales_Rep_Capacity__c(
            Sales_Rep__c = null,
            Region__c = 'Global',
            Max_Daily_Leads__c = null,
            Current_Assigned_Leads__c = null,
            Is_Available__c = true
        );
        insert sparseCapacity;

        Lead auditLead = buildLead('North', 'Technology', 800);
        insert auditLead;

        Lead_Routing_Audit__c sparseAudit = new Lead_Routing_Audit__c(
            Lead__c = auditLead.Id,
            Assigned_Rep__c = null,
            Routing_Rule_Applied__c = 'Sparse_Rule',
            Routing_Status__c = 'Queued_Capacity_Full',
            Processing_Time_Ms__c = null
        );
        insert sparseAudit;

        Sales_Rep_Capacity__c doomed = new Sales_Rep_Capacity__c(
            Region__c = 'North',
            Industry_Specialty__c = 'Technology',
            Max_Daily_Leads__c = 5,
            Current_Assigned_Leads__c = 0,
            Is_Available__c = true
        );
        insert doomed;
        Id doomedId = doomed.Id;
        delete doomed;

        Test.startTest();

        List<RepCapacityController.RepCapacityView> views =
            RepCapacityController.getRepCapacities('Global');
        RepCapacityController.RepCapacityView sparseView;
        for (RepCapacityController.RepCapacityView view : views) {
            if (view.id == sparseCapacity.Id) {
                sparseView = view;
            }
        }
        System.assertNotEquals(null, sparseView, 'The sparse lane must be returned.');
        System.assertEquals('', sparseView.repName);
        System.assertEquals(0, sparseView.currentAssigned);
        System.assertEquals(0, sparseView.maxDaily);
        System.assertEquals(0, sparseView.utilization);

        List<RepCapacityController.AuditView> audits = RepCapacityController.getRecentAudits(50);
        RepCapacityController.AuditView sparseViewAudit;
        for (RepCapacityController.AuditView audit : audits) {
            if (audit.id == sparseAudit.Id) {
                sparseViewAudit = audit;
            }
        }
        System.assertNotEquals(null, sparseViewAudit, 'The sparse audit must be returned.');
        System.assertEquals('Unassigned', sparseViewAudit.repName);
        System.assertEquals(0, sparseViewAudit.processingMs);

        RepCapacityController.updateRepCapacity(sparseCapacity.Id, true, 5);

        try {
            RepCapacityController.updateRepCapacity(doomedId, true, 5);
            System.assert(false, 'A missing capacity row must be rejected.');
        } catch (AuraHandledException expected) {
            System.assert(expected.getMessage().contains('not found'));
        }

        Test.stopTest();
    }

    // ------------------------------------------------------------------
    // 15. Framework base hooks
    // ------------------------------------------------------------------
    @IsTest
    static void coversFrameworkBaseHooks() {
        HookCoverageHandler hooks = new HookCoverageHandler();
        System.assertEquals('TriggerHandler', hooks.getHandlerName());
        hooks.callAllHooks();

        DefaultNameHandler defaultName = new DefaultNameHandler();
        System.assertEquals('TriggerHandler', defaultName.getHandlerName());
    }

    private class HookCoverageHandler extends TriggerHandler {
        public void callAllHooks() {
            beforeInsert();
            beforeUpdate();
            beforeDelete();
            afterInsert();
            afterUpdate();
            afterDelete();
            afterUndelete();
        }
    }

    private class DefaultNameHandler extends TriggerHandler {
    }

    // ------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------
    private static User buildUser(Id profileId, String alias) {
        userSequence++;
        String uniqueKey =
            alias +
            '.' +
            userSequence +
            '.' +
            DateTime.now().getTime() +
            '@example.routing.test';
        return new User(
            Alias = alias,
            Email = uniqueKey,
            EmailEncodingKey = 'UTF-8',
            LastName = alias,
            LanguageLocaleKey = 'en_US',
            LocaleSidKey = 'en_US',
            ProfileId = profileId,
            TimeZoneSidKey = 'America/Los_Angeles',
            UserName = uniqueKey,
            IsActive = true
        );
    }

    private static Lead buildLead(String region, String industry, Integer index) {
        return new Lead(
            LastName = 'Routing ' + index,
            Company = 'Acme ' + index,
            Status = OPEN_NOT_CONTACTED,
            Region__c = region,
            Industry = industry
        );
    }

    private static List<Sales_Rep_Capacity__c> getNorthCapacities() {
        return [
            SELECT
                Id,
                Sales_Rep__c,
                Region__c,
                Industry_Specialty__c,
                Max_Daily_Leads__c,
                Current_Assigned_Leads__c,
                Is_Available__c
            FROM Sales_Rep_Capacity__c
            WHERE Region__c = 'North' AND Industry_Specialty__c = 'Technology'
        ];
    }

    private static void disableNonNorthCapacities() {
        List<Sales_Rep_Capacity__c> others = [
            SELECT Id, Is_Available__c, Max_Daily_Leads__c
            FROM Sales_Rep_Capacity__c
            WHERE Region__c != 'North' OR Industry_Specialty__c != 'Technology'
        ];
        for (Sales_Rep_Capacity__c capacity : others) {
            capacity.Is_Available__c = false;
            capacity.Max_Daily_Leads__c = 0;
        }
        if (!others.isEmpty()) {
            update others;
        }
    }

    private static Id getQueueId() {
        List<Group> queues = [
            SELECT Id
            FROM Group
            WHERE Type = 'Queue' AND DeveloperName = 'Unassigned_Overflow_Queue'
            LIMIT 1
        ];
        return queues.isEmpty() ? null : queues[0].Id;
    }

    private static void assertSlaWindow(DateTime deadline, Integer minutes, DateTime reference) {
        System.assertNotEquals(null, deadline);
        System.assert(deadline >= reference.addMinutes(minutes - 1));
        System.assert(deadline <= reference.addMinutes(minutes + 1));
    }
}
