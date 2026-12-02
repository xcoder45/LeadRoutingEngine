/**
 * Apex boundary for the Lead Routing Command Center LWC suite.
 *
 * All reads are user-mode SOQL and are passed through stripInaccessible before
 * leaving Apex. All writes use FOR UPDATE plus AccessLevel.USER_MODE.
 */
public with sharing class RepCapacityController {
    private static final Integer DEFAULT_AUDIT_LIMIT = 10;
    private static final Integer MAX_AUDIT_LIMIT = 50;
    private static final Integer MAX_DAILY_CAP = 10000;

    @AuraEnabled(cacheable=true)
    public static List<RepCapacityView> getRepCapacities(String regionFilter) {
        List<Sales_Rep_Capacity__c> records;

        if (String.isBlank(regionFilter) || regionFilter == 'All') {
            records = [
                SELECT
                    Id,
                    Name,
                    Sales_Rep__c,
                    Sales_Rep__r.Name,
                    Region__c,
                    Industry_Specialty__c,
                    Max_Daily_Leads__c,
                    Current_Assigned_Leads__c,
                    Is_Available__c,
                    Last_Assigned_Timestamp__c
                FROM Sales_Rep_Capacity__c
                WITH USER_MODE
                ORDER BY Region__c ASC, Name ASC
            ];
        } else {
            records = [
                SELECT
                    Id,
                    Name,
                    Sales_Rep__c,
                    Sales_Rep__r.Name,
                    Region__c,
                    Industry_Specialty__c,
                    Max_Daily_Leads__c,
                    Current_Assigned_Leads__c,
                    Is_Available__c,
                    Last_Assigned_Timestamp__c
                FROM Sales_Rep_Capacity__c
                WHERE Region__c = :regionFilter OR Region__c = 'Global'
                WITH USER_MODE
                ORDER BY Region__c ASC, Name ASC
            ];
        }

        SObjectAccessDecision decision = Security.stripInaccessible(
            AccessType.READABLE,
            records
        );

        List<RepCapacityView> views = new List<RepCapacityView>();
        for (SObject record : decision.getRecords()) {
            views.add(new RepCapacityView((Sales_Rep_Capacity__c) record));
        }
        return views;
    }

    @AuraEnabled(cacheable=true)
    public static KpiView getKpis() {
        KpiView kpi = new KpiView();
        kpi.assignedToday = [
            SELECT COUNT()
            FROM Lead
            WHERE Assigned_At__c = TODAY
                AND Routing_Status__c IN ('Assigned', 'Escalated')
            WITH USER_MODE
        ];
        kpi.queuedOverflow = [
            SELECT COUNT()
            FROM Lead
            WHERE Routing_Status__c = 'Queued'
            WITH USER_MODE
        ];
        kpi.slaBreaches = [
            SELECT COUNT()
            FROM Lead_Routing_Audit__c
            WHERE Routing_Status__c = 'Escalated_SLA_Breach'
                AND CreatedDate = TODAY
            WITH USER_MODE
        ];
        kpi.generatedAt = System.now();
        return kpi;
    }

    @AuraEnabled(cacheable=true)
    public static List<AuditView> getRecentAudits(Integer limitSize) {
        Integer safeLimit = DEFAULT_AUDIT_LIMIT;
        if (limitSize != null && limitSize > 0) {
            safeLimit = Math.min(limitSize, MAX_AUDIT_LIMIT);
        }

        List<Lead_Routing_Audit__c> audits = [
            SELECT
                Id,
                Lead__c,
                Lead__r.Name,
                Assigned_Rep__c,
                Assigned_Rep__r.Name,
                Routing_Rule_Applied__c,
                Routing_Status__c,
                Processing_Time_Ms__c,
                CreatedDate
            FROM Lead_Routing_Audit__c
            WITH USER_MODE
            ORDER BY CreatedDate DESC
            LIMIT :safeLimit
        ];

        SObjectAccessDecision decision = Security.stripInaccessible(
            AccessType.READABLE,
            audits
        );

        List<AuditView> views = new List<AuditView>();
        for (SObject record : decision.getRecords()) {
            views.add(new AuditView((Lead_Routing_Audit__c) record));
        }
        return views;
    }

    @AuraEnabled
    public static void updateRepCapacity(
        Id capacityId,
        Boolean isAvailable,
        Integer maxDailyLeads
    ) {
        try {
            if (capacityId == null) {
                throw buildException('A capacity record id is required.');
            }
            if (maxDailyLeads == null || maxDailyLeads < 0 || maxDailyLeads > MAX_DAILY_CAP) {
                throw buildException(
                    'Max daily leads must be between 0 and ' + MAX_DAILY_CAP + '.'
                );
            }

            List<Sales_Rep_Capacity__c> capacities = [
                SELECT Id, Current_Assigned_Leads__c, Max_Daily_Leads__c, Is_Available__c
                FROM Sales_Rep_Capacity__c
                WHERE Id = :capacityId
                WITH USER_MODE
                FOR UPDATE
            ];
            if (capacities.isEmpty()) {
                throw buildException('Capacity record not found or not accessible.');
            }

            Sales_Rep_Capacity__c capacity = capacities[0];
            Integer currentAssigned = capacity.Current_Assigned_Leads__c == null
                ? 0
                : capacity.Current_Assigned_Leads__c.intValue();

            if (maxDailyLeads < currentAssigned) {
                throw buildException(
                    'Max daily leads cannot be lower than the currently assigned count (' +
                    currentAssigned +
                    ').'
                );
            }

            capacity.Max_Daily_Leads__c = maxDailyLeads;
            if (isAvailable != null) {
                capacity.Is_Available__c = isAvailable;
            }

            SObjectAccessDecision decision = Security.stripInaccessible(
                AccessType.UPDATABLE,
                new List<Sales_Rep_Capacity__c>{ capacity }
            );
            if (!decision.getRecords().isEmpty()) {
                Database.update(decision.getRecords(), AccessLevel.USER_MODE);
            }
        } catch (AuraHandledException handled) {
            throw handled;
        } catch (Exception unexpected) {
            throw buildException('Unable to update capacity: ' + unexpected.getMessage());
        }
    }

    @AuraEnabled
    public static Id runOverflowDrainNow() {
        try {
            return Database.executeBatch(new OverflowDrainBatch(), 200);
        } catch (Exception unexpected) {
            throw buildException(
                'Unable to start the overflow drain: ' + unexpected.getMessage()
            );
        }
    }

    private static AuraHandledException buildException(String message) {
        AuraHandledException handled = new AuraHandledException(message);
        handled.setMessage(message);
        return handled;
    }

    public class RepCapacityView {
        @AuraEnabled
        public Id id;
        @AuraEnabled
        public String name;
        @AuraEnabled
        public Id repId;
        @AuraEnabled
        public String repName;
        @AuraEnabled
        public String region;
        @AuraEnabled
        public String industry;
        @AuraEnabled
        public Integer currentAssigned;
        @AuraEnabled
        public Integer maxDaily;
        @AuraEnabled
        public Boolean isAvailable;
        @AuraEnabled
        public DateTime lastAssigned;
        @AuraEnabled
        public Integer utilization;
        @AuraEnabled
        public Boolean isAtCapacity;

        public RepCapacityView(Sales_Rep_Capacity__c capacity) {
            Integer current = capacity.Current_Assigned_Leads__c == null
                ? 0
                : capacity.Current_Assigned_Leads__c.intValue();
            Integer max = capacity.Max_Daily_Leads__c == null
                ? 0
                : capacity.Max_Daily_Leads__c.intValue();

            this.id = capacity.Id;
            this.name = capacity.Name;
            this.repId = capacity.Sales_Rep__c;
            this.repName = capacity.Sales_Rep__r == null
                ? ''
                : capacity.Sales_Rep__r.Name;
            this.region = capacity.Region__c;
            this.industry = capacity.Industry_Specialty__c;
            this.currentAssigned = current;
            this.maxDaily = max;
            this.isAvailable = capacity.Is_Available__c == true;
            this.lastAssigned = capacity.Last_Assigned_Timestamp__c;
            this.utilization = max > 0 ? Math.min(100, (current * 100) / max) : 0;
            this.isAtCapacity = max > 0 && current >= max;
        }
    }

    public class KpiView {
        @AuraEnabled
        public Integer assignedToday;
        @AuraEnabled
        public Integer queuedOverflow;
        @AuraEnabled
        public Integer slaBreaches;
        @AuraEnabled
        public DateTime generatedAt;
    }

    public class AuditView {
        @AuraEnabled
        public Id id;
        @AuraEnabled
        public Id leadId;
        @AuraEnabled
        public String leadName;
        @AuraEnabled
        public Id repId;
        @AuraEnabled
        public String repName;
        @AuraEnabled
        public String rule;
        @AuraEnabled
        public String status;
        @AuraEnabled
        public Integer processingMs;
        @AuraEnabled
        public String createdDate;

        public AuditView(Lead_Routing_Audit__c audit) {
            this.id = audit.Id;
            this.leadId = audit.Lead__c;
            this.leadName = audit.Lead__r == null ? 'Lead' : audit.Lead__r.Name;
            this.repId = audit.Assigned_Rep__c;
            this.repName = audit.Assigned_Rep__r == null
                ? 'Unassigned'
                : audit.Assigned_Rep__r.Name;
            this.rule = audit.Routing_Rule_Applied__c;
            this.status = audit.Routing_Status__c;
            this.processingMs = audit.Processing_Time_Ms__c == null
                ? 0
                : audit.Processing_Time_Ms__c.intValue();
            this.createdDate = audit.CreatedDate == null
                ? ''
                : audit.CreatedDate.format('MMM d, yyyy h:mm a');
        }
    }
}
