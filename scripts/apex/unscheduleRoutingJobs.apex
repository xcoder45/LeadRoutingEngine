// ---------------------------------------------------------------------------
// Abort routing background jobs so Apex classes can be redeployed.
//
// Salesforce blocks Apex class deployments while schedulable/batch jobs that
// reference those classes are pending. Run this before a deployment, then
// re-run the seed script to schedule the jobs again.
//
//   sf apex run --file scripts/apex/unscheduleRoutingJobs.apex --target-org <alias>
//   sf project deploy start --source-dir force-app --target-org <alias> --wait 20
//   sf apex run --file scripts/apex/seedRoutingData.apex --target-org <alias>
// ---------------------------------------------------------------------------

Set<Id> jobIds = new Set<Id>();

for (CronTrigger cronJob : [
    SELECT Id
    FROM CronTrigger
    WHERE CronJobDetail.Name LIKE 'Lead SLA Escalation%'
        OR CronJobDetail.Name = 'Daily Capacity Reset (midnight)'
]) {
    jobIds.add(cronJob.Id);
}

for (AsyncApexJob batchJob : [
    SELECT Id
    FROM AsyncApexJob
    WHERE
        ApexClass.Name IN (
            'LeadSLAEscalationBatch',
            'OverflowDrainBatch',
            'DailyCapacityResetSchedulable'
        )
        AND Status IN ('Queued', 'Processing', 'Preparing', 'Holding')
]) {
    jobIds.add(batchJob.Id);
}

for (Id jobId : jobIds) {
    try {
        System.abortJob(jobId);
    } catch (Exception ignored) {
        // The job already finished or was aborted elsewhere.
    }
}

System.debug('Aborted ' + jobIds.size() + ' routing job(s).');
