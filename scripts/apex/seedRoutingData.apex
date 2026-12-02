// ---------------------------------------------------------------------------
// Lead Routing Engine - seed data
//
// Run with:
//   sf apex run --file scripts/apex/seedRoutingData.apex --target-org <alias>
//
// Creates one capacity lane per active standard user (up to six), inserts a
// spread of sample leads so the routing engine has work to do, and schedules
// the SLA escalation and midnight reset jobs once.
// ---------------------------------------------------------------------------

List<User> reps = [
    SELECT Id, Name
    FROM User
    WHERE IsActive = true AND UserType = 'Standard'
    ORDER BY CreatedDate
    LIMIT 6
];

if (reps.isEmpty()) {
    System.debug('No active standard users found. Create at least one rep first.');
    return;
}

Set<Id> alreadySeeded = new Set<Id>();
for (Sales_Rep_Capacity__c existing : [
    SELECT Id, Sales_Rep__c
    FROM Sales_Rep_Capacity__c
    WHERE Sales_Rep__c IN :reps
]) {
    alreadySeeded.add(existing.Sales_Rep__c);
}

List<String> laneRegions = new List<String>{
    'North', 'South', 'East', 'West', 'Global', 'North'
};
List<String> laneIndustries = new List<String>{
    'Technology', 'Finance', 'Healthcare', 'Manufacturing', null, 'Finance'
};
List<Decimal> laneMaxima = new List<Decimal>{ 40, 30, 25, 25, 50, 20 };

List<Sales_Rep_Capacity__c> capacities = new List<Sales_Rep_Capacity__c>();
for (Integer i = 0; i < reps.size(); i++) {
    if (alreadySeeded.contains(reps[i].Id)) {
        continue;
    }
    Integer lane = Math.mod(i, laneRegions.size());
    capacities.add(
        new Sales_Rep_Capacity__c(
            Sales_Rep__c = reps[i].Id,
            Region__c = laneRegions[lane],
            Industry_Specialty__c = laneIndustries[lane],
            Max_Daily_Leads__c = laneMaxima[lane],
            Current_Assigned_Leads__c = 0,
            Is_Available__c = true
        )
    );
}

if (!capacities.isEmpty()) {
    insert capacities;
}
System.debug('Seeded ' + capacities.size() + ' capacity lane(s).');

List<String> leadRegions = new List<String>{
    'North', 'South', 'East', 'West', 'Global'
};
List<String> leadIndustries = new List<String>{
    'Technology', 'Finance', 'Healthcare', 'Manufacturing', 'Retail'
};

Set<String> existingLeadNames = new Set<String>();
for (Lead existing : [
    SELECT LastName
    FROM Lead
    WHERE LastName LIKE 'Seed Lead %'
    LIMIT 1000
]) {
    existingLeadNames.add(existing.LastName);
}

List<Lead> leads = new List<Lead>();
for (Integer i = 0; i < 24; i++) {
    String leadName = 'Seed Lead ' + i;
    if (existingLeadNames.contains(leadName)) {
        continue;
    }
    leads.add(
        new Lead(
            LastName = leadName,
            Company = 'Seed Co ' + i,
            Status = 'Open - Not Contacted',
            Region__c = leadRegions[Math.mod(i, leadRegions.size())],
            Industry = leadIndustries[Math.mod(i, leadIndustries.size())],
            LeadSource = 'Web'
        )
    );
}
if (!leads.isEmpty()) {
    insert leads;
}
System.debug('Inserted ' + leads.size() + ' sample lead(s).');

Integer assignedToday = [
    SELECT COUNT()
    FROM Lead
    WHERE Assigned_At__c = TODAY
        AND Routing_Status__c IN ('Assigned', 'Escalated')
];
Integer queued = [
    SELECT COUNT()
    FROM Lead
    WHERE Routing_Status__c = 'Queued'
];
Integer audits = [SELECT COUNT() FROM Lead_Routing_Audit__c];

System.debug('Assigned today: ' + assignedToday);
System.debug('Queued overflow: ' + queued);
System.debug('Audit rows: ' + audits);

// ---------------------------------------------------------------------------
// Schedule the background jobs once. Re-running the script is safe.
//
// Salesforce requires the seconds and minutes fields to be single integers,
// so a 15-minute cadence is expressed as four hourly jobs at :00, :15, :30
// and :45.
// ---------------------------------------------------------------------------
List<Integer> escalationMinutes = new List<Integer>{ 0, 15, 30, 45 };
Set<String> scheduledJobs = new Set<String>();
for (CronTrigger cronJob : [
    SELECT Id, CronJobDetail.Name
    FROM CronTrigger
    WHERE CronJobDetail.Name IN (
        'Lead SLA Escalation (00 min)',
        'Lead SLA Escalation (15 min)',
        'Lead SLA Escalation (30 min)',
        'Lead SLA Escalation (45 min)',
        'Daily Capacity Reset (midnight)'
    )
]) {
    scheduledJobs.add(cronJob.CronJobDetail.Name);
}

for (Integer minute : escalationMinutes) {
    String jobName =
        'Lead SLA Escalation (' + String.valueOf(minute).leftPad(2, '0') + ' min)';
    if (!scheduledJobs.contains(jobName)) {
        System.schedule(
            jobName,
            '0 ' + minute + ' * * * ?',
            new LeadSLAEscalationBatch()
        );
        System.debug('Scheduled ' + jobName + '.');
    }
}

if (!scheduledJobs.contains('Daily Capacity Reset (midnight)')) {
    System.schedule(
        'Daily Capacity Reset (midnight)',
        '0 0 0 * * ?',
        new DailyCapacityResetSchedulable()
    );
    System.debug('Scheduled daily capacity reset at midnight.');
}

System.debug('Seed complete. Open the Lead Routing Center tab to see live data.');
