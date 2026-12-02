import { LightningElement, wire } from 'lwc';
import {
    publish,
    subscribe,
    unsubscribe,
    MessageContext
} from 'lightning/messageService';
import LEAD_ROUTING_CHANNEL from '@salesforce/messageChannel/LeadRoutingChannel__c';
import getRepCapacities from '@salesforce/apex/RepCapacityController.getRepCapacities';
import updateRepCapacity from '@salesforce/apex/RepCapacityController.updateRepCapacity';
import { refreshApex } from '@salesforce/apex';
import { ShowToastEvent } from 'lightning/platformShowToastEvent';

const REGION_OPTIONS = [
    { label: 'All Regions', value: 'All' },
    { label: 'North', value: 'North' },
    { label: 'South', value: 'South' },
    { label: 'East', value: 'East' },
    { label: 'West', value: 'West' },
    { label: 'Global', value: 'Global' }
];

export default class RepCapacityManager extends LightningElement {
    @wire(MessageContext)
    messageContext;

    regionFilter = 'All';
    capacities = [];
    error;
    isLoading = false;
    wiredResult;
    subscription;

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
    }

    @wire(getRepCapacities, { regionFilter: '$regionFilter' })
    wiredCapacities(result) {
        this.wiredResult = result;
        const { data, error } = result;

        if (data) {
            this.capacities = data.map((capacity) => {
                const utilization = Math.min(100, Math.max(0, capacity.utilization || 0));
                return {
                    ...capacity,
                    barStyle: `width: ${utilization}%;`,
                    barClass: capacity.isAtCapacity
                        ? 'bar-fill bar-fill_full'
                        : 'bar-fill',
                    stateClass: capacity.isAtCapacity
                        ? 'state state_full'
                        : 'state',
                    availableLabel: capacity.isAvailable ? 'Available' : 'Paused'
                };
            });
            this.error = undefined;
        } else if (error) {
            this.error = this.reduceError(error);
            this.capacities = [];
        }
    }

    get regionOptions() {
        return REGION_OPTIONS;
    }

    get hasCapacities() {
        return this.capacities.length > 0;
    }

    handleMessage(message) {
        if (
            message &&
            (message.actionType === 'OVERFLOW_DRAIN_REQUESTED' ||
                message.actionType === 'CAPACITY_UPDATED')
        ) {
            this.refresh();
        }
    }

    handleRegionChange(event) {
        this.regionFilter = event.detail.value;
        this.publishMessage(null, 'REGION_FILTER_CHANGED');
    }

    handleToggle(event) {
        const capacityId = event.currentTarget.dataset.id;
        const isAvailable = event.target.checked;
        this.saveCapacity(capacityId, isAvailable, null);
    }

    handleMaxChange(event) {
        const capacityId = event.currentTarget.dataset.id;
        const rawValue = event.target.value;
        if (rawValue === '' || rawValue === null || rawValue === undefined) {
            return;
        }
        const maxDailyLeads = Number(rawValue);
        if (!Number.isFinite(maxDailyLeads)) {
            return;
        }
        this.saveCapacity(capacityId, null, maxDailyLeads);
    }

    async saveCapacity(capacityId, isAvailable, maxDailyLeads) {
        const current = this.capacities.find((item) => item.id === capacityId);
        if (!current) {
            return;
        }

        this.isLoading = true;
        try {
            await updateRepCapacity({
                capacityId,
                isAvailable:
                    isAvailable === null ? current.isAvailable : isAvailable,
                maxDailyLeads:
                    maxDailyLeads === null ? current.maxDaily : maxDailyLeads
            });
            await this.refresh();
            this.publishMessage(capacityId, 'CAPACITY_UPDATED');
            this.toast('Capacity updated', `${current.repName || 'Rep'} is now in sync.`, 'success');
        } catch (error) {
            this.error = this.reduceError(error);
            this.toast('Unable to update capacity', this.error, 'error');
            await this.refresh();
        } finally {
            this.isLoading = false;
        }
    }

    async refresh() {
        if (this.wiredResult) {
            await refreshApex(this.wiredResult);
        }
    }

    publishMessage(recordId, actionType) {
        publish(this.messageContext, LEAD_ROUTING_CHANNEL, {
            recordId: recordId || '',
            actionType,
            regionFilter: this.regionFilter
        });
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
