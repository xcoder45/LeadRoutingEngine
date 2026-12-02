/**
 * Lead trigger handler.
 *
 * Before insert: normalises routing defaults so every lead entering the
 * pipeline has a region and a routing status.
 *
 * After insert: sends new leads to the routing engine.
 *
 * After update: re-routes leads that were manually reset to Unassigned.
 * All DML performed by the routing service is protected by the framework's
 * recursion guard, so the subsequent Lead update does not re-enter routing.
 */
public with sharing class LeadTriggerHandler extends TriggerHandler {
    public static final String HANDLER_NAME = 'LeadTriggerHandler';
    private static final String STATUS_UNASSIGNED = 'Unassigned';
    private static final String REGION_GLOBAL = 'Global';

    public override String getHandlerName() {
        return HANDLER_NAME;
    }

    protected override void beforeInsert() {
        for (Lead leadRecord : (List<Lead>) Trigger.new) {
            if (String.isBlank(leadRecord.Region__c)) {
                leadRecord.Region__c = REGION_GLOBAL;
            }
            if (String.isBlank(leadRecord.Routing_Status__c)) {
                leadRecord.Routing_Status__c = STATUS_UNASSIGNED;
            }
        }
    }

    protected override void beforeUpdate() {
        for (Lead leadRecord : (List<Lead>) Trigger.new) {
            if (String.isBlank(leadRecord.Region__c)) {
                leadRecord.Region__c = REGION_GLOBAL;
            }
        }
    }

    protected override void afterInsert() {
        List<Lead> leadsToRoute = new List<Lead>();
        for (Lead leadRecord : (List<Lead>) Trigger.new) {
            if (isRoutable(leadRecord)) {
                leadsToRoute.add(leadRecord.clone(true, false, false, false));
            }
        }
        if (!leadsToRoute.isEmpty()) {
            LeadRoutingService.routeNewLeads(leadsToRoute);
        }
    }

    protected override void afterUpdate() {
        List<Lead> leadsToRoute = new List<Lead>();
        for (Lead leadRecord : (List<Lead>) Trigger.new) {
            Lead oldLead = (Lead) Trigger.oldMap.get(leadRecord.Id);
            if (
                leadRecord.Routing_Status__c == STATUS_UNASSIGNED &&
                oldLead != null &&
                oldLead.Routing_Status__c != STATUS_UNASSIGNED
            ) {
                leadsToRoute.add(leadRecord.clone(true, false, false, false));
            }
        }
        if (!leadsToRoute.isEmpty()) {
            LeadRoutingService.routeNewLeads(leadsToRoute);
        }
    }

    private Boolean isRoutable(Lead leadRecord) {
        return String.isBlank(leadRecord.Routing_Status__c) ||
            leadRecord.Routing_Status__c == STATUS_UNASSIGNED;
    }
}
