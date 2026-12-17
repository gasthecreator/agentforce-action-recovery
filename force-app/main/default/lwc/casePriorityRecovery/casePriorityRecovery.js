import { LightningElement, wire } from 'lwc';
import { CurrentPageReference } from 'lightning/navigation';
import LightningConfirm from 'lightning/confirm';
import loadReview from '@salesforce/apex/CasePriorityRecovery.loadReview';
import submitRecovery from '@salesforce/apex/CasePriorityRecovery.submitRecovery';
import approveRecovery from '@salesforce/apex/CasePriorityRecovery.approveRecovery';

export default class CasePriorityRecovery extends LightningElement {
    planInput = '';
    planNumber;
    supervisorUsername = '';
    review;
    error;
    busy = false;

    @wire(CurrentPageReference)
    setPage(pageReference) {
        const planNumber = pageReference?.state?.c__planNumber?.trim().toUpperCase();
        if (planNumber && this.planNumber !== planNumber) {
            this.planInput = planNumber;
            this.openPlan(planNumber);
        }
    }

    get openDisabled() {
        return this.busy || !this.planInput.trim();
    }

    get approveLabel() {
        return this.review?.taskId ? 'Approve and restore both' : 'Approve and restore priority';
    }

    get submitDisabled() {
        return this.busy || !this.supervisorUsername.trim();
    }

    get taskUrl() {
        return this.review?.taskId ? `/lightning/r/Task/${this.review.taskId}/view` : undefined;
    }

    handlePlanInput(event) {
        this.planInput = event.target.value;
    }

    handleSupervisorInput(event) {
        this.supervisorUsername = event.target.value;
    }

    handleOpen() {
        if (!this.openDisabled) {
            this.openPlan(this.planInput.trim().toUpperCase());
        }
    }

    openPlan(planNumber) {
        this.planNumber = planNumber;
        this.supervisorUsername = '';
        this.review = undefined;
        this.error = undefined;
        this.busy = true;
        this.load(planNumber);
    }

    async handleSubmit() {
        const planNumber = this.review?.planNumber;
        if (!this.review?.canSubmit || this.submitDisabled) {
            return;
        }

        this.busy = true;
        this.error = undefined;
        try {
            const review = await submitRecovery({
                planNumber,
                supervisorUsername: this.supervisorUsername.trim()
            });
            if (this.planNumber === planNumber) {
                this.review = review;
            }
        } catch (error) {
            if (this.planNumber === planNumber) {
                this.error = error?.body?.message || 'Salesforce could not submit the recovery plan.';
            }
        } finally {
            if (this.planNumber === planNumber) {
                this.busy = false;
            }
        }
    }

    async load(planNumber) {
        try {
            const review = await loadReview({ planNumber });
            if (this.planNumber === planNumber) {
                this.review = review;
            }
        } catch (error) {
            if (this.planNumber === planNumber) {
                this.error = error?.body?.message || 'Salesforce could not load the recovery plan.';
            }
        } finally {
            if (this.planNumber === planNumber) {
                this.busy = false;
            }
        }
    }

    async handleApprove() {
        const review = this.review;
        if (this.busy || !review?.canApprove) {
            return;
        }

        this.busy = true;
        this.error = undefined;
        try {
            const priorityChange = `Restore Case ${review.caseNumber} from ${review.currentPriority} to ${review.proposedPriority}`;
            const taskChange = review.taskId
                ? ` and its Task due date from ${review.currentTaskDueDate} to ${review.proposedTaskDueDate}`
                : '';
            const confirmed = await LightningConfirm.open({
                label: this.approveLabel,
                message: `${priorityChange}${taskChange} using plan ${review.planNumber}?`
            });
            if (confirmed && this.planNumber === review.planNumber) {
                const receipt = await approveRecovery({ planNumber: review.planNumber });
                if (this.planNumber === review.planNumber) {
                    this.review = receipt;
                }
            }
        } catch (error) {
            if (this.planNumber === review.planNumber) {
                this.error = error?.body?.message || 'Salesforce could not approve this recovery.';
            }
        } finally {
            if (this.planNumber === review.planNumber) {
                this.busy = false;
            }
        }
    }
}
