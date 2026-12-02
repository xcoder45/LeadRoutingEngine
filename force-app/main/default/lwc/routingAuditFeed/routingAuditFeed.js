import { LightningElement, wire } from 'lwc';
import {
    publish,
    subscribe,
    unsubscribe,
    MessageContext
} from 'lightning/messageService';
import LEAD_ROUTING_CHANNEL from '@salesforce/messageChannel/LeadRoutingChannel__c';
import getKpis from '@salesforce/apex/RepCapacityController.getKpis';
import getRecentAudits from '@salesforce/apex/RepCapacityController.getRecentAudits';
import runOverflowDrainNow from '@salesforce/apex/RepCapacityController.runOverflowDrainNow';
import { refreshApex } from '@salesforce/apex';
import { ShowToastEvent } from 'lightning/platformShowToastEvent';

const COLUMNS = [
    { label: 'Lead', fieldName: 'leadName', type: 'text' },
    { label: 'Rep', fieldName: 'repName', type: 'text' },
    { label: 'Rule', fieldName: 'rule', type: 'text' },
    { label: 'Status', fieldName: 'status', type: 'text' },
    {
        label: 'Latency (ms)',
        fieldName: 'processingMs',
        type: 'number',
        cellAttributes: { alignment: 'right' }
    },
    { label: 'When', fieldName: 'createdDate', type: 'text' }
];

const EMPTY_KPI = {
    assignedToday: 0,
    queuedOverflow: 0,
    slaBreaches: 0
};

export default class RoutingAuditFeed extends LightningElement {
    @wire(MessageContext)
    messageContext;

    columns = COLUMNS;
    kpi = EMPTY_KPI;
    audits = [];
    error;
    isDraining = false;
    wiredKpiResult;
    wiredAuditResult;
    subscription;
    refreshTimer;

    connectedCallback() {
        this.subscription = subscribe(
            this.messageContext,
            LEAD_ROUTING_CHANNEL,
            (message) => this.handleMessage(message)
        );
    }

    disconnectedCallback() {
        unsubscribe(this.subscription);
        this.subscription = undefined;
        if (this.refreshTimer) {
            clearTimeout(this.refreshTimer);
        }
    }

    @wire(getKpis)
    wiredKpis(result) {
        this.wiredKpiResult = result;
        const { data, error } = result;
        if (data) {
            this.kpi = data;
            this.error = undefined;
        } else if (error) {
            this.error = this.reduceError(error);
        }
    }

    @wire(getRecentAudits, { limitSize: 8 })
    wiredAudits(result) {
        this.wiredAuditResult = result;
        const { data, error } = result;
        if (data) {
            this.audits = data.map((audit) => ({
                ...audit,
                processingMs: audit.processingMs || 0
            }));
            this.error = undefined;
        } else if (error) {
            this.error = this.reduceError(error);
            this.audits = [];
        }
    }

    get hasAudits() {
        return this.audits.length > 0;
    }

    get drainButtonLabel() {
        return this.isDraining ? 'Starting drain...' : 'Run Overflow Drain Now';
    }

    handleMessage(message) {
        if (
            message &&
            (message.actionType === 'CAPACITY_UPDATED' ||
                message.actionType === 'OVERFLOW_DRAIN_REQUESTED' ||
                message.actionType === 'REGION_FILTER_CHANGED')
        ) {
            this.refreshAll();
        }
    }

    async handleDrain() {
        this.isDraining = true;
        try {
            await runOverflowDrainNow();
            this.toast(
                'Overflow drain started',
                'Queued leads will be re-routed by the batch job.',
                'success'
            );
            publish(this.messageContext, LEAD_ROUTING_CHANNEL, {
                recordId: '',
                actionType: 'OVERFLOW_DRAIN_REQUESTED',
                regionFilter: ''
            });
            this.refreshTimer = setTimeout(() => this.refreshAll(), 2500);
        } catch (error) {
            this.error = this.reduceError(error);
            this.toast('Unable to start drain', this.error, 'error');
        } finally {
            this.isDraining = false;
        }
    }

    async handleRefresh() {
        await this.refreshAll();
    }

    async refreshAll() {
        const promises = [];
        if (this.wiredKpiResult) {
            promises.push(refreshApex(this.wiredKpiResult));
        }
        if (this.wiredAuditResult) {
            promises.push(refreshApex(this.wiredAuditResult));
        }
        try {
            await Promise.all(promises);
        } catch (error) {
            this.error = this.reduceError(error);
        }
    }

    toast(title, message, variant) {
        this.dispatchEvent(new ShowToastEvent({ title, message, variant }));
    }

    reduceError(error) {
        if (Array.isArray(error?.body)) {
            return error.body.map((item) => item.message).join(', ');
        }
        return error?.body?.message || error?.message || 'Unexpected error';
    }
}
