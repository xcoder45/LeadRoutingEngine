/**
 * Midnight capacity reset.
 *
 * Resets every rep's daily counter to zero, then enqueues the overflow drain
 * batch so queued leads can be re-routed into the newly available capacity.
 * Schedule with a CRON expression such as:
 *   System.schedule('Daily Capacity Reset', '0 0 0 * * ?',
 *       new DailyCapacityResetSchedulable());
 */
public with sharing class DailyCapacityResetSchedulable implements Schedulable {
    public static final Integer DRAIN_BATCH_SIZE = 200;

    public void execute(SchedulableContext schedulableContext) {
        List<Sales_Rep_Capacity__c> capacities = [
            SELECT Id, Current_Assigned_Leads__c
            FROM Sales_Rep_Capacity__c
            WHERE Current_Assigned_Leads__c != 0
            WITH USER_MODE
        ];

        for (Sales_Rep_Capacity__c capacity : capacities) {
            capacity.Current_Assigned_Leads__c = 0;
        }

        if (!capacities.isEmpty()) {
            SObjectAccessDecision capacityDecision = Security.stripInaccessible(
                AccessType.UPDATABLE,
                capacities
            );
            if (!capacityDecision.getRecords().isEmpty()) {
                Database.update(capacityDecision.getRecords(), AccessLevel.USER_MODE);
            }
        }

        Database.executeBatch(new OverflowDrainBatch(), DRAIN_BATCH_SIZE);
    }
}
