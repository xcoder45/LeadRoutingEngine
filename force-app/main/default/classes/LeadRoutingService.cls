/**
 * High-volume, metadata-driven lead routing engine.
 *
 *  - Bulk safe: no SOQL or DML inside loops, 200+ leads per transaction.
 *  - Concurrency safe: capacity rows are locked with FOR UPDATE before any
 *    in-memory counter is incremented.
 *  - Fairness: lowest load first, then oldest Last_Assigned_Timestamp__c,
 *    with a deterministic Id tie-breaker.
 *  - Security: user-mode SOQL, AccessLevel.USER_MODE DML and
 *    Security.stripInaccessible() at every write boundary.
 *  - Auditability: every decision produces a Lead_Routing_Audit__c row.
 */
public with sharing class LeadRoutingService {
    public static final String QUEUE_DEVELOPER_NAME = 'Unassigned_Overflow_Queue';
    public static final String DEFAULT_RULE_NAME = 'Default_Rule';

    private static final String STATUS_UNASSIGNED = 'Unassigned';
    private static final String STATUS_ASSIGNED = 'Assigned';
    private static final String STATUS_QUEUED = 'Queued';
    private static final String STATUS_ESCALATED = 'Escalated';
    private static final String REGION_GLOBAL = 'Global';
    private static final Integer DEFAULT_SLA_MINUTES = 30;

    private enum RoutingMode {
        INITIAL_ROUTE,
        QUEUED_DRAIN,
        SLA_ESCALATION
    }

    @TestVisible
    private static List<Territory_Routing_Rule__mdt> rulesOverride;

    private static List<Territory_Routing_Rule__mdt> cachedRules;
    private static Id cachedQueueId;
    private static Boolean queueResolved = false;

    public static void routeNewLeads(List<Lead> leads) {
        routeLeads(leads, RoutingMode.INITIAL_ROUTE);
    }

    public static void drainQueuedLeads(List<Lead> leads) {
        routeLeads(leads, RoutingMode.QUEUED_DRAIN);
    }

    public static void escalateLeads(List<Lead> leads) {
        routeLeads(leads, RoutingMode.SLA_ESCALATION);
    }

    @TestVisible
    private static void clearCaches() {
        cachedRules = null;
        cachedQueueId = null;
        queueResolved = false;
        rulesOverride = null;
    }

    private static void routeLeads(List<Lead> inputLeads, RoutingMode mode) {
        if (inputLeads == null || inputLeads.isEmpty()) {
            return;
        }

        Long startMs = System.now().getTime();
        List<Lead> work = new List<Lead>();
        Set<String> regions = new Set<String>();
        Set<Id> relatedOwnerIds = new Set<Id>();

        for (Lead sourceLead : inputLeads) {
            if (sourceLead == null || sourceLead.Id == null) {
                continue;
            }
            if (!isEligible(sourceLead, mode)) {
                continue;
            }

            Lead cloneLead = sourceLead.clone(true, false, false, false);
            if (String.isBlank(cloneLead.Region__c)) {
                cloneLead.Region__c = REGION_GLOBAL;
            }
            work.add(cloneLead);
            regions.add(cloneLead.Region__c);

            if (mode == RoutingMode.SLA_ESCALATION && cloneLead.OwnerId != null) {
                relatedOwnerIds.add(cloneLead.OwnerId);
            }
        }

        if (work.isEmpty()) {
            return;
        }

        List<Territory_Routing_Rule__mdt> rules = getActiveRules();
        List<Sales_Rep_Capacity__c> capacities = lockAndLoadCapacities(regions, relatedOwnerIds);

        Map<Id, Sales_Rep_Capacity__c> capacityById = new Map<Id, Sales_Rep_Capacity__c>();
        Map<Id, List<Sales_Rep_Capacity__c>> capacitiesByOwner =
            new Map<Id, List<Sales_Rep_Capacity__c>>();

        for (Sales_Rep_Capacity__c capacity : capacities) {
            capacityById.put(capacity.Id, capacity);
            if (capacity.Sales_Rep__c != null) {
                if (!capacitiesByOwner.containsKey(capacity.Sales_Rep__c)) {
                    capacitiesByOwner.put(
                        capacity.Sales_Rep__c,
                        new List<Sales_Rep_Capacity__c>()
                    );
                }
                capacitiesByOwner.get(capacity.Sales_Rep__c).add(capacity);
            }
        }

        Set<Id> modifiedCapacityIds = new Set<Id>();
        Map<Id, Id> currentOwnerByLeadId = new Map<Id, Id>();

        if (mode == RoutingMode.SLA_ESCALATION) {
            for (Lead workLead : work) {
                currentOwnerByLeadId.put(workLead.Id, workLead.OwnerId);
                decrementOwnerCapacity(workLead, capacitiesByOwner, modifiedCapacityIds);
            }
        }

        List<CapacityRank> ranks = rankCapacities(capacities);
        DateTime assignmentTime = System.now();
        Long elapsed = System.now().getTime() - startMs;
        Integer processingMs = elapsed < 1 ? 1 : (Integer) elapsed;

        // Resolve the queue once, outside the per-lead loop, so the hot path
        // stays free of SOQL calls inside loops.
        Id overflowQueueId = getOverflowQueueId();

        List<Lead> leadsToUpdate = new List<Lead>();
        List<Lead_Routing_Audit__c> audits = new List<Lead_Routing_Audit__c>();

        for (Lead workLead : work) {
            Territory_Routing_Rule__mdt rule = findBestRule(workLead, rules);
            Integer slaMinutes = resolveSlaMinutes(rule);

            CapacityRank selected = selectCapacity(workLead, ranks, currentOwnerByLeadId);
            Boolean assigned = selected != null;

            if (assigned) {
                selected.load += 1;
                selected.lastAssigned = assignmentTime;
                selected.capacity.Current_Assigned_Leads__c = selected.load;
                selected.capacity.Last_Assigned_Timestamp__c = assignmentTime;
                modifiedCapacityIds.add(selected.capacity.Id);

                workLead.OwnerId = selected.capacity.Sales_Rep__c;
                workLead.Assigned_At__c = assignmentTime;
                workLead.Routing_Status__c = mode == RoutingMode.SLA_ESCALATION
                    ? STATUS_ESCALATED
                    : STATUS_ASSIGNED;
            } else {
                workLead.Assigned_At__c = null;
                workLead.Routing_Status__c = STATUS_QUEUED;
                if (overflowQueueId != null) {
                    workLead.OwnerId = overflowQueueId;
                }
            }

            workLead.SLA_Deadline__c = assignmentTime.addMinutes(slaMinutes);

            if (mode != RoutingMode.QUEUED_DRAIN || assigned) {
                leadsToUpdate.add(workLead);
                audits.add(buildAudit(workLead, selected, rule, mode, processingMs));
            }
        }

        persist(modifiedCapacityIds, capacityById, leadsToUpdate, audits);
    }

    private static Boolean isEligible(Lead leadRecord, RoutingMode mode) {
        if (mode == RoutingMode.INITIAL_ROUTE) {
            return String.isBlank(leadRecord.Routing_Status__c) ||
                leadRecord.Routing_Status__c == STATUS_UNASSIGNED;
        }
        if (mode == RoutingMode.QUEUED_DRAIN) {
            return leadRecord.Routing_Status__c == STATUS_QUEUED;
        }
        return leadRecord.Routing_Status__c == STATUS_ASSIGNED;
    }

    private static List<Territory_Routing_Rule__mdt> getActiveRules() {
        if (rulesOverride != null) {
            return rulesOverride;
        }
        if (cachedRules == null) {
            // Custom metadata records are configuration, not user data: they
            // have no CRUD/FLS surface to enforce. getAll() avoids SOQL
            // entirely and sidesteps the restricted SOQL grammar that applies
            // to __mdt types in some API versions.
            cachedRules = new List<Territory_Routing_Rule__mdt>();
            for (
                Territory_Routing_Rule__mdt rule :
                Territory_Routing_Rule__mdt.getAll().values()
            ) {
                if (rule.Is_Active__c == true) {
                    cachedRules.add(rule);
                }
            }
        }
        return cachedRules;
    }

    private static Territory_Routing_Rule__mdt findBestRule(
        Lead leadRecord,
        List<Territory_Routing_Rule__mdt> rules
    ) {
        Territory_Routing_Rule__mdt best;
        for (Territory_Routing_Rule__mdt candidate : rules) {
            if (!ruleMatches(candidate, leadRecord)) {
                continue;
            }
            if (best == null || isBetterRule(candidate, best, leadRecord)) {
                best = candidate;
            }
        }
        return best;
    }

    private static Boolean ruleMatches(
        Territory_Routing_Rule__mdt rule,
        Lead leadRecord
    ) {
        String leadRegion = String.isBlank(leadRecord.Region__c)
            ? REGION_GLOBAL
            : leadRecord.Region__c;
        String ruleRegion = rule.Region__c;

        Boolean regionMatch = String.isBlank(ruleRegion) ||
            ruleRegion == REGION_GLOBAL ||
            ruleRegion == leadRegion;
        Boolean industryMatch = String.isBlank(rule.Industry__c) ||
            rule.Industry__c == leadRecord.Industry;

        return regionMatch && industryMatch;
    }

    private static Boolean isBetterRule(
        Territory_Routing_Rule__mdt candidate,
        Territory_Routing_Rule__mdt currentBest,
        Lead leadRecord
    ) {
        Integer candidatePriority = candidate.Priority_Order__c == null
            ? 999999
            : candidate.Priority_Order__c.intValue();
        Integer bestPriority = currentBest.Priority_Order__c == null
            ? 999999
            : currentBest.Priority_Order__c.intValue();

        if (candidatePriority != bestPriority) {
            return candidatePriority < bestPriority;
        }

        Integer candidateSpecificity = ruleSpecificity(candidate, leadRecord);
        Integer bestSpecificity = ruleSpecificity(currentBest, leadRecord);
        if (candidateSpecificity != bestSpecificity) {
            return candidateSpecificity > bestSpecificity;
        }

        String candidateName = candidate.DeveloperName == null ? '' : candidate.DeveloperName;
        String bestName = currentBest.DeveloperName == null ? '' : currentBest.DeveloperName;
        return candidateName.compareTo(bestName) < 0;
    }

    private static Integer ruleSpecificity(
        Territory_Routing_Rule__mdt rule,
        Lead leadRecord
    ) {
        Integer score = 0;
        if (
            String.isNotBlank(rule.Region__c) &&
            rule.Region__c != REGION_GLOBAL &&
            rule.Region__c == leadRecord.Region__c
        ) {
            score += 2;
        }
        if (String.isNotBlank(rule.Industry__c)) {
            score += 1;
        }
        return score;
    }

    private static Integer resolveSlaMinutes(Territory_Routing_Rule__mdt rule) {
        if (rule == null || rule.SLA_Minutes__c == null) {
            return DEFAULT_SLA_MINUTES;
        }
        Integer minutes = rule.SLA_Minutes__c.intValue();
        return minutes > 0 ? minutes : DEFAULT_SLA_MINUTES;
    }

    private static List<Sales_Rep_Capacity__c> lockAndLoadCapacities(
        Set<String> regions,
        Set<Id> relatedOwnerIds
    ) {
        // FOR UPDATE is the concurrency boundary. ORDER BY is intentionally
        // omitted because Salesforce does not allow it with row locking.
        // All matching territory rows are locked in one statement to reduce
        // the deadlock window across concurrent routing transactions.
        return [
            SELECT
                Id,
                Sales_Rep__c,
                Sales_Rep__r.IsActive,
                Region__c,
                Industry_Specialty__c,
                Max_Daily_Leads__c,
                Current_Assigned_Leads__c,
                Is_Available__c,
                Last_Assigned_Timestamp__c
            FROM Sales_Rep_Capacity__c
            WHERE (
                Region__c IN :regions
                OR Region__c = 'Global'
                OR Sales_Rep__c IN :relatedOwnerIds
            )
            WITH USER_MODE
            FOR UPDATE
        ];
    }

    private static List<CapacityRank> rankCapacities(
        List<Sales_Rep_Capacity__c> capacities
    ) {
        List<CapacityRank> ranks = new List<CapacityRank>();
        for (Sales_Rep_Capacity__c capacity : capacities) {
            ranks.add(new CapacityRank(capacity));
        }
        ranks.sort();
        return ranks;
    }

    private static CapacityRank selectCapacity(
        Lead leadRecord,
        List<CapacityRank> ranks,
        Map<Id, Id> currentOwnerByLeadId
    ) {
        String leadRegion = String.isBlank(leadRecord.Region__c)
            ? REGION_GLOBAL
            : leadRecord.Region__c;
        Id currentOwnerId = currentOwnerByLeadId.get(leadRecord.Id);

        CapacityRank best;
        for (CapacityRank rank : ranks) {
            Sales_Rep_Capacity__c capacity = rank.capacity;

            if (capacity.Sales_Rep__c == null) {
                continue;
            }
            if (capacity.Sales_Rep__r == null || capacity.Sales_Rep__r.IsActive != true) {
                continue;
            }
            if (capacity.Is_Available__c != true) {
                continue;
            }
            if (rank.load >= maxDailyLeads(capacity)) {
                continue;
            }
            if (currentOwnerId != null && capacity.Sales_Rep__c == currentOwnerId) {
                continue;
            }

            String capacityRegion = capacity.Region__c;
            if (
                String.isNotBlank(leadRegion) &&
                leadRegion != REGION_GLOBAL &&
                String.isNotBlank(capacityRegion) &&
                capacityRegion != REGION_GLOBAL &&
                capacityRegion != leadRegion
            ) {
                continue;
            }

            if (
                String.isNotBlank(capacity.Industry_Specialty__c) &&
                capacity.Industry_Specialty__c != leadRecord.Industry
            ) {
                continue;
            }

            // Re-evaluate the ranking for every lead. Loads and timestamps
            // change as the batch progresses, so selecting the first row from
            // a list sorted once at the start would drift from true
            // lowest-load / oldest-assignment fairness.
            if (best == null || rank.compareTo(best) < 0) {
                best = rank;
            }
        }
        return best;
    }

    private static void decrementOwnerCapacity(
        Lead leadRecord,
        Map<Id, List<Sales_Rep_Capacity__c>> capacitiesByOwner,
        Set<Id> modifiedCapacityIds
    ) {
        if (leadRecord.OwnerId == null) {
            return;
        }
        List<Sales_Rep_Capacity__c> ownerCapacities = capacitiesByOwner.get(leadRecord.OwnerId);
        if (ownerCapacities == null || ownerCapacities.isEmpty()) {
            return;
        }

        Sales_Rep_Capacity__c target;
        for (Sales_Rep_Capacity__c capacity : ownerCapacities) {
            if (
                currentAssigned(capacity) > 0 &&
                capacity.Region__c == leadRecord.Region__c &&
                (
                    String.isBlank(capacity.Industry_Specialty__c) ||
                    capacity.Industry_Specialty__c == leadRecord.Industry
                )
            ) {
                target = capacity;
                break;
            }
        }
        if (target == null) {
            for (Sales_Rep_Capacity__c capacity : ownerCapacities) {
                if (currentAssigned(capacity) > 0) {
                    target = capacity;
                    break;
                }
            }
        }
        if (target == null) {
            return;
        }

        target.Current_Assigned_Leads__c = currentAssigned(target) - 1;
        modifiedCapacityIds.add(target.Id);
    }

    private static Integer currentAssigned(Sales_Rep_Capacity__c capacity) {
        return capacity.Current_Assigned_Leads__c == null
            ? 0
            : capacity.Current_Assigned_Leads__c.intValue();
    }

    private static Integer maxDailyLeads(Sales_Rep_Capacity__c capacity) {
        return capacity.Max_Daily_Leads__c == null
            ? 0
            : capacity.Max_Daily_Leads__c.intValue();
    }

    private static Lead_Routing_Audit__c buildAudit(
        Lead leadRecord,
        CapacityRank selected,
        Territory_Routing_Rule__mdt rule,
        RoutingMode mode,
        Integer processingMs
    ) {
        String auditStatus;
        if (mode == RoutingMode.SLA_ESCALATION) {
            auditStatus = 'Escalated_SLA_Breach';
        } else if (selected != null) {
            auditStatus = 'Assigned';
        } else {
            auditStatus = 'Queued_Capacity_Full';
        }

        String ruleName = rule == null ? DEFAULT_RULE_NAME : rule.DeveloperName;
        if (String.isBlank(ruleName)) {
            ruleName = DEFAULT_RULE_NAME;
        }

        Id assignedRepId;
        if (selected != null) {
            assignedRepId = selected.capacity.Sales_Rep__c;
        }

        return new Lead_Routing_Audit__c(
            Lead__c = leadRecord.Id,
            Assigned_Rep__c = assignedRepId,
            Routing_Rule_Applied__c = ruleName.abbreviate(100),
            Routing_Status__c = auditStatus,
            Processing_Time_Ms__c = processingMs
        );
    }

    private static void persist(
        Set<Id> modifiedCapacityIds,
        Map<Id, Sales_Rep_Capacity__c> capacityById,
        List<Lead> leadsToUpdate,
        List<Lead_Routing_Audit__c> audits
    ) {
        if (!modifiedCapacityIds.isEmpty()) {
            List<Sales_Rep_Capacity__c> capacitiesToUpdate =
                new List<Sales_Rep_Capacity__c>();
            for (Id capacityId : modifiedCapacityIds) {
                if (capacityById.containsKey(capacityId)) {
                    capacitiesToUpdate.add(capacityById.get(capacityId));
                }
            }
            if (!capacitiesToUpdate.isEmpty()) {
                SObjectAccessDecision capacityDecision = Security.stripInaccessible(
                    AccessType.UPDATABLE,
                    capacitiesToUpdate
                );
                if (!capacityDecision.getRecords().isEmpty()) {
                    Database.update(capacityDecision.getRecords(), AccessLevel.USER_MODE);
                }
            }
        }

        if (!leadsToUpdate.isEmpty()) {
            SObjectAccessDecision leadDecision = Security.stripInaccessible(
                AccessType.UPDATABLE,
                leadsToUpdate
            );
            if (!leadDecision.getRecords().isEmpty()) {
                Database.update(leadDecision.getRecords(), AccessLevel.USER_MODE);
            }
        }

        if (!audits.isEmpty()) {
            SObjectAccessDecision auditDecision = Security.stripInaccessible(
                AccessType.CREATABLE,
                audits
            );
            if (!auditDecision.getRecords().isEmpty()) {
                Database.insert(auditDecision.getRecords(), AccessLevel.USER_MODE);
            }
        }
    }

    private static Id getOverflowQueueId() {
        if (!queueResolved) {
            // Queue discovery is infrastructure metadata (a public group), not
            // user-owned data. System mode keeps routing working even when the
            // caller that inserted the lead has no Group visibility.
            List<Group> queues = [
                SELECT Id
                FROM Group
                WHERE Type = 'Queue' AND DeveloperName = :QUEUE_DEVELOPER_NAME
                WITH SYSTEM_MODE
                LIMIT 1
            ];
            cachedQueueId = queues.isEmpty() ? null : queues[0].Id;
            queueResolved = true;
        }
        return cachedQueueId;
    }

    private class CapacityRank implements Comparable {
        public Sales_Rep_Capacity__c capacity;
        public Integer load;
        public DateTime lastAssigned;
        public String idValue;

        public CapacityRank(Sales_Rep_Capacity__c capacity) {
            this.capacity = capacity;
            this.load = currentAssigned(capacity);
            this.lastAssigned = capacity.Last_Assigned_Timestamp__c;
            this.idValue = String.valueOf(capacity.Id);
        }

        public Integer compareTo(Object other) {
            CapacityRank that = (CapacityRank) other;

            if (load != that.load) {
                return load < that.load ? -1 : 1;
            }

            Long thisTime = lastAssigned == null ? 0L : lastAssigned.getTime();
            Long thatTime = that.lastAssigned == null ? 0L : that.lastAssigned.getTime();
            if (thisTime != thatTime) {
                return thisTime < thatTime ? -1 : 1;
            }

            return idValue.compareTo(that.idValue);
        }
    }
}
