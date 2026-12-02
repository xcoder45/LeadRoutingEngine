/**
 * Batch drain for leads parked in the overflow queue.
 *
 * The batch is intentionally thin: all locking, matching, auditing and DML is
 * delegated to LeadRoutingService so the same rules apply to real-time and
 * asynchronous routing paths.
 */
public with sharing class OverflowDrainBatch implements Database.Batchable<SObject> {
    public Database.QueryLocator start(Database.BatchableContext batchContext) {
        return Database.getQueryLocator([
            SELECT Id, Region__c, Industry, Routing_Status__c, OwnerId, SLA_Deadline__c, Status
            FROM Lead
            WHERE Routing_Status__c = 'Queued'
            WITH USER_MODE
        ]);
    }

    public void execute(Database.BatchableContext batchContext, List<Lead> scope) {
        LeadRoutingService.drainQueuedLeads(scope);
    }

    public void finish(Database.BatchableContext batchContext) {
        // Intentionally empty. Extend here for reporting or notifications.
    }
}
