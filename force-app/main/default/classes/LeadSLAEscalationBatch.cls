/**
 * Scheduled + batch SLA escalation.
 *
 * Finds Assigned leads still in "Open - Not Contacted" whose SLA deadline has
 * passed, then hands them to LeadRoutingService. The service frees the old
 * rep's capacity, marks the lead Escalated (or Queued when no rep is
 * available), re-routes it, and writes an Escalated_SLA_Breach audit row.
 */
public with sharing class LeadSLAEscalationBatch implements Database.Batchable<SObject>, Schedulable {
    public static final Integer DEFAULT_BATCH_SIZE = 200;

    public Database.QueryLocator start(Database.BatchableContext batchContext) {
        DateTime now = System.now();
        return Database.getQueryLocator([
            SELECT Id, Region__c, Industry, Routing_Status__c, OwnerId, SLA_Deadline__c, Status
            FROM Lead
            WHERE Routing_Status__c = 'Assigned'
                AND Status = 'Open - Not Contacted'
                AND SLA_Deadline__c != null
                AND SLA_Deadline__c < :now
            WITH USER_MODE
        ]);
    }

    public void execute(Database.BatchableContext batchContext, List<Lead> scope) {
        LeadRoutingService.escalateLeads(scope);
    }

    public void finish(Database.BatchableContext batchContext) {
        // Intentionally empty. Extend here for notifications or dashboards.
    }

    /**
     * Schedulable entry point. Salesforce requires integer seconds/minutes,
     * so schedule four jobs for a 15-minute cadence:
     *   System.schedule('Lead SLA Escalation (00 min)', '0 0 * * * ?',
     *       new LeadSLAEscalationBatch());
     *   ... repeat for minutes 15, 30 and 45.
     */
    public void execute(SchedulableContext schedulableContext) {
        Database.executeBatch(new LeadSLAEscalationBatch(), DEFAULT_BATCH_SIZE);
    }
}
