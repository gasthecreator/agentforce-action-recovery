public with sharing class CasePriorityRecovery {
    private static final String ESCALATION_OPERATION = 'EscalateCasePriority/v1';
    private static final Integer REVIEW_MINUTES = 15;
    private static final String READY = 'READY';
    private static final String SUBMITTED = 'SUBMITTED';
    private static final String STALE = 'STALE';
    private static final String EXPIRED = 'EXPIRED';
    private static final String RESTORED = 'RESTORED';
    private static final String UNAVAILABLE = 'UNAVAILABLE';
    private static final String NEWER_EDIT =
        'Recovery blocked. Case priority changed after the original action.';
    private static final String COMPOUND_NEWER_EDIT =
        'Recovery blocked. The Case or follow-up Task changed after the original action.';

    private enum ReviewAction { LOAD, SUBMIT, APPROVE }

    public class Request {
        @InvocableVariable(label='Original action run number'
            description='The exact run number from the escalation journal, such as AR-0000.' required=true)
        public String runNumber;
    }

    public class Result {
        @InvocableVariable(label='Preview status')
        public String status;
        @InvocableVariable(label='Recovery plan number')
        public String planNumber;
        @InvocableVariable(label='Open the recovery review')
        public String reviewUrl;
        @InvocableVariable(label='Preview result message')
        public String message;
    }

    private class Journal {
        Agent_Action_Change__c priority;
        Agent_Action_Change__c dueDate;
        Id taskId;
        Date originalDueDate;
        Date updatedDueDate;
        Integer size = 0;

        void add(Agent_Action_Change__c line) {
            size++;
            if (line.Field_API_Name__c == 'Priority' && line.Task_Record_Id__c == null) {
                priority = line;
            } else if (line.Field_API_Name__c == 'ActivityDate' && line.Task_Record_Id__c != null) {
                dueDate = line;
                try {
                    taskId = Id.valueOf(line.Task_Record_Id__c);
                    originalDueDate = Date.valueOf(line.Before_Value__c);
                    updatedDueDate = Date.valueOf(line.After_Value__c);
                } catch (Exception invalidJournal) {
                    taskId = null;
                }
            }
        }

        Boolean isCompound() {
            return priority != null
                && priority.Action_Run__r.Operation__c == EscalateCaseAndRescheduleTask.OPERATION;
        }

        Boolean isValid() {
            if (priority == null || priority.Case__c == null || priority.Action_Run__c == null
                || String.isBlank(priority.Before_Value__c) || priority.Before_Value__c == priority.After_Value__c) {
                return false;
            }
            if (!isCompound()) {
                return size == 1 && priority.Action_Run__r.Operation__c == ESCALATION_OPERATION;
            }
            return size == 2 && dueDate != null && dueDate.Case__c == priority.Case__c
                && dueDate.Action_Run__c == priority.Action_Run__c && taskId != null
                && taskId.getSObjectType() == Task.SObjectType
                && originalDueDate != null && updatedDueDate != null && originalDueDate != updatedDueDate;
        }
    }

    // These private records stay behind the plan's participant check. Case and Task access always uses user mode.
    private without sharing class PlanRecords {
        List<Recovery_Plan__c> find(String planNumber, Id actor, Boolean supervisor, String lockClause) {
            String participant = supervisor
                ? '(CreatedById = :actor OR (Assigned_Reviewer__c = :actor AND Submitted_At__c != NULL))'
                : 'CreatedById = :actor';
            return Database.queryWithBinds(
                'SELECT Id, Name, CreatedDate, CreatedById, CreatedBy.Name, Case__c, Original_Change__c, State__c, '
                + 'Expected_Priority__c, Proposed_Priority__c, Expected_Revision__c, Approved_At__c, '
                + 'Approved_By__r.Name, Restored_Revision__c, Original_Task_Change__c, Expected_Task_Due_Date__c, '
                + 'Proposed_Task_Due_Date__c, Expected_Task_Revision__c, Restored_Task_Revision__c, '
                + 'Assigned_Reviewer__c, Assigned_Reviewer__r.Name, Submitted_At__c '
                + 'FROM Recovery_Plan__c WHERE Name = :number AND ' + participant + lockClause,
                new Map<String, Object>{ 'number' => planNumber, 'actor' => actor }, AccessLevel.SYSTEM_MODE
            );
        }

        Journal journalFor(Recovery_Plan__c plan, Boolean requester, String lockClause) {
            Set<Id> changeIds = new Set<Id>{ plan.Original_Change__c };
            if (plan.Original_Task_Change__c != null) {
                changeIds.add(plan.Original_Task_Change__c);
            }
            Journal journal = new Journal();
            for (Agent_Action_Change__c line : (List<Agent_Action_Change__c>) Database.queryWithBinds(
                'SELECT Id, Case__c, Before_Value__c, After_Value__c, After_Revision__c, Field_API_Name__c, '
                + 'Task_Record_Id__c, Action_Run__c, Action_Run__r.Name, Action_Run__r.Operation__c '
                + 'FROM Agent_Action_Change__c WHERE Id IN :changeIds' + lockClause,
                new Map<String, Object>{ 'changeIds' => changeIds },
                requester ? AccessLevel.USER_MODE : AccessLevel.SYSTEM_MODE
            )) {
                journal.add(line);
            }
            return journal;
        }

        Id findSupervisor(String username, Id requester) {
            if (String.isBlank(username)) {
                return null;
            }
            List<PermissionSetAssignment> assignments = [
                SELECT AssigneeId FROM PermissionSetAssignment
                WHERE Assignee.Username = :username AND Assignee.IsActive = true AND AssigneeId != :requester
                    AND PermissionSet.Name = 'Case_Recovery_Supervisor' AND IsActive = true
                WITH SYSTEM_MODE LIMIT 1
            ];
            return assignments.isEmpty() ? null : assignments[0].AssigneeId;
        }

        void save(Recovery_Plan__c plan) {
            update as system plan;
        }

        Recovery_Plan__c receipt(Id planId) {
            return [
                SELECT Assigned_Reviewer__r.Name, Submitted_At__c, Approved_By__r.Name, Approved_At__c
                FROM Recovery_Plan__c WHERE Id = :planId WITH SYSTEM_MODE
            ];
        }
    }

    @InvocableMethod(
        label='Preview Case Priority Recovery'
        description='Previews a journaled Case escalation, including its Task change when present. Does not update either record.'
    )
    public static List<Result> prepare(List<Request> requests) {
        List<Result> results = new List<Result>();
        if (requests == null || requests.isEmpty()) {
            return results;
        }
        Boolean allowed = canReview();
        Set<String> runNumbers = new Set<String>();
        for (Request request : requests) {
            Result result = new Result();
            results.add(result);
            if (!allowed) {
                result.status = 'NOT_AUTHORIZED';
                result.message = 'You do not have permission to prepare Case priority recoveries.';
            } else if (request == null || String.isBlank(request.runNumber)) {
                result.status = 'RUN_NUMBER_REQUIRED';
                result.message = 'Enter the exact action run number, such as AR-0000.';
            } else {
                runNumbers.add(normalize(request.runNumber));
            }
        }
        if (runNumbers.isEmpty()) {
            return results;
        }

        Map<String, Journal> journals = new Map<String, Journal>();
        Set<String> operations = new Set<String>{ ESCALATION_OPERATION, EscalateCaseAndRescheduleTask.OPERATION };
        Set<Id> caseIds = new Set<Id>();
        for (Agent_Action_Change__c change : [
            SELECT Id, Case__c, Before_Value__c, After_Value__c, After_Revision__c, Field_API_Name__c,
                Task_Record_Id__c, Action_Run__c, Action_Run__r.Name, Action_Run__r.Operation__c
            FROM Agent_Action_Change__c
            WHERE Action_Run__r.Name IN :runNumbers AND Action_Run__r.Operation__c IN :operations
            WITH USER_MODE
        ]) {
            String key = normalize(change.Action_Run__r.Name);
            if (!journals.containsKey(key)) {
                journals.put(key, new Journal());
            }
            journals.get(key).add(change);
            if (change.Case__c != null) {
                caseIds.add(change.Case__c);
            }
        }
        Map<Id, Case> cases = new Map<Id, Case>([
            SELECT Id, CaseNumber, Priority, Priority_Revision__c, Compound_Revision__c
            FROM Case WHERE Id IN :caseIds WITH USER_MODE
        ]);
        Set<Id> taskIds = new Set<Id>();
        if (EscalateCaseAndRescheduleTask.canUpdateTask()) {
            for (Journal journal : journals.values()) {
                if (journal.isCompound() && journal.isValid()) {
                    taskIds.add(journal.taskId);
                }
            }
        }
        Map<Id, Task> tasks = new Map<Id, Task>();
        if (!taskIds.isEmpty()) {
            tasks = new Map<Id, Task>([
                SELECT Id, WhatId, IsClosed, IsRecurrence, ActivityDate, Compound_Revision__c
                FROM Task WHERE Id IN :taskIds WITH USER_MODE
            ]);
        }

        Map<String, Recovery_Plan__c> plansByRun = new Map<String, Recovery_Plan__c>();
        for (Integer i = 0; i < requests.size(); i++) {
            Result result = results[i];
            if (result.status != null) {
                continue;
            }
            String key = normalize(requests[i].runNumber);
            Journal journal = journals.get(key);
            if (journal == null || !journal.isValid()) {
                result.status = UNAVAILABLE;
                result.message = 'This run does not identify an accessible, recoverable escalation.';
                continue;
            }
            Agent_Action_Change__c change = journal.priority;
            Case ticket = cases.get(change.Case__c);
            Boolean compound = journal.isCompound();
            Task followUp = compound ? tasks.get(journal.taskId) : null;
            if (ticket == null || (compound && followUp == null)) {
                result.status = UNAVAILABLE;
                result.message = 'The records in this recovery are unavailable to the current user.';
            } else if (!matchesCase(ticket, compound, change.After_Value__c, change.After_Revision__c)
                || (compound && !matchesTask(followUp, ticket.Id, journal.updatedDueDate, journal.dueDate.After_Revision__c))) {
                result.status = STALE;
                result.message = compound ? COMPOUND_NEWER_EDIT : NEWER_EDIT;
            } else if (!plansByRun.containsKey(key)) {
                Recovery_Plan__c plan = new Recovery_Plan__c(
                    Case__c = ticket.Id, Original_Change__c = change.Id, State__c = READY,
                    Expected_Priority__c = change.After_Value__c, Proposed_Priority__c = change.Before_Value__c,
                    Expected_Revision__c = change.After_Revision__c
                );
                if (compound) {
                    plan.Original_Task_Change__c = journal.dueDate.Id;
                    plan.Expected_Task_Due_Date__c = journal.updatedDueDate;
                    plan.Proposed_Task_Due_Date__c = journal.originalDueDate;
                    plan.Expected_Task_Revision__c = journal.dueDate.After_Revision__c;
                }
                plansByRun.put(key, plan);
            }
        }
        if (plansByRun.isEmpty()) {
            return results;
        }

        // Only this service writes review plans. The journal and business records were queried in user mode.
        List<Recovery_Plan__c> plans = plansByRun.values();
        insert as system plans;
        Set<Id> planIds = new Map<Id, Recovery_Plan__c>(plans).keySet();
        Map<Id, Recovery_Plan__c> savedPlans = new Map<Id, Recovery_Plan__c>([
            SELECT Id, Name FROM Recovery_Plan__c WHERE Id IN :planIds WITH SYSTEM_MODE
        ]);
        for (Integer i = 0; i < requests.size(); i++) {
            Result result = results[i];
            if (result.status != null) {
                continue;
            }
            String key = normalize(requests[i].runNumber);
            Recovery_Plan__c plan = plansByRun.get(key);
            result.status = READY;
            result.planNumber = savedPlans.get(plan.Id).Name;
            result.reviewUrl = URL.getOrgDomainUrl().toExternalForm()
                + '/lightning/cmp/c__casePriorityRecovery?c__planNumber='
                + EncodingUtil.urlEncode(result.planNumber, 'UTF-8');
            result.message = 'Review ' + result.planNumber + ' for ' + key + ' proposes restoring Case '
                + cases.get(plan.Case__c).CaseNumber + ' from ' + plan.Expected_Priority__c + ' to '
                + plan.Proposed_Priority__c + '.';
            if (plan.Original_Task_Change__c != null) {
                result.message += ' Restore the follow-up Task due date from ' + String.valueOf(plan.Expected_Task_Due_Date__c)
                    + ' to ' + String.valueOf(plan.Proposed_Task_Due_Date__c) + ' in the same approval.';
            }
            result.message += ' Open the review page to submit the plan to a different supervisor for approval.';
        }
        return results;
    }

    @AuraEnabled
    public static CasePriorityRecoveryView loadReview(String planNumber) {
        return review(planNumber, ReviewAction.LOAD, null);
    }

    @AuraEnabled
    public static CasePriorityRecoveryView submitRecovery(String planNumber, String supervisorUsername) {
        return review(planNumber, ReviewAction.SUBMIT, supervisorUsername?.trim());
    }

    @AuraEnabled
    public static CasePriorityRecoveryView approveRecovery(String planNumber) {
        return review(planNumber, ReviewAction.APPROVE, null);
    }

    private static CasePriorityRecoveryView review(String planNumber, ReviewAction action, String supervisorUsername) {
        CasePriorityRecoveryView view = new CasePriorityRecoveryView();
        view.status = UNAVAILABLE;
        view.message = 'This recovery plan is unavailable to the current user.';
        view.canApprove = false;
        view.canSubmit = false;
        if (!canReview() || String.isBlank(planNumber)) {
            return view;
        }

        Id actor = UserInfo.getUserId();
        Boolean supervisor = FeatureManagement.checkPermission('Approve_Assigned_Case_Recovery');
        String lockSuffix = action == ReviewAction.LOAD ? '' : ' FOR UPDATE';
        PlanRecords records = new PlanRecords();
        List<Recovery_Plan__c> plans = records.find(normalize(planNumber), actor, supervisor, lockSuffix);
        if (plans.size() != 1) {
            return view;
        }
        Recovery_Plan__c plan = plans[0];
        Boolean requester = plan.CreatedById == actor;
        if (action == ReviewAction.SUBMIT && !requester) {
            return view;
        }
        if (action == ReviewAction.APPROVE) {
            if (requester) {
                view.status = 'SELF_APPROVAL_BLOCKED';
                view.message = 'The requester cannot approve their own recovery plan.';
                return view;
            }
            if (!supervisor || plan.Assigned_Reviewer__c != actor || plan.Submitted_At__c == null) {
                return view;
            }
        }
        Journal journal = records.journalFor(plan, requester, lockSuffix);
        if (!journal.isValid() || journal.priority.Id != plan.Original_Change__c
            || journal.priority.Case__c != plan.Case__c) {
            return view;
        }
        Boolean compound = journal.isCompound();
        List<Case> cases = Database.queryWithBinds(
            'SELECT Id, CaseNumber, Priority, Priority_Revision__c, Compound_Revision__c '
            + 'FROM Case WHERE Id = :caseId' + lockSuffix,
            new Map<String, Object>{ 'caseId' => plan.Case__c }, AccessLevel.USER_MODE
        );
        if (cases.size() != 1) {
            return view;
        }

        Case ticket = cases[0];
        Task followUp;
        if (compound) {
            if (!EscalateCaseAndRescheduleTask.canUpdateTask()) {
                return view;
            }
            List<Task> tasks = Database.queryWithBinds(
                'SELECT Id, WhatId, Subject, IsClosed, IsRecurrence, ActivityDate, Compound_Revision__c '
                + 'FROM Task WHERE Id = :taskId' + lockSuffix,
                new Map<String, Object>{ 'taskId' => journal.taskId }, AccessLevel.USER_MODE
            );
            if (tasks.size() != 1) {
                return view;
            }
            followUp = tasks[0];
            view.taskId = followUp.Id;
            view.taskSubject = followUp.Subject;
            view.currentTaskDueDate = followUp.ActivityDate;
            view.proposedTaskDueDate = plan.Proposed_Task_Due_Date__c;
            view.currentTaskRevision = followUp.Compound_Revision__c;
            view.expectedTaskRevision = plan.Expected_Task_Revision__c;
        }

        view.planNumber = plan.Name;
        view.runNumber = journal.priority.Action_Run__r.Name;
        view.caseNumber = ticket.CaseNumber;
        view.currentPriority = ticket.Priority;
        view.currentRevision = caseRevision(ticket, compound);
        view.proposedPriority = plan.Proposed_Priority__c;
        view.expectedRevision = plan.Expected_Revision__c;
        view.expiresAt = plan.CreatedDate.addMinutes(REVIEW_MINUTES);
        view.requestedBy = plan.CreatedBy.Name;
        view.assignedReviewer = plan.Assigned_Reviewer__r?.Name;
        view.submittedAt = plan.Submitted_At__c;
        if (plan.State__c == RESTORED) {
            view.status = RESTORED;
            view.message = compound ? 'This recovery already restored the Case priority and Task due date.'
                : 'This recovery already restored the Case priority.';
            view.approvedAt = plan.Approved_At__c;
            view.approvedBy = plan.Approved_By__r?.Name;
            view.restoredRevision = plan.Restored_Revision__c;
            view.restoredTaskRevision = plan.Restored_Task_Revision__c;
            return view;
        }
        Boolean transitionsPlan = (action == ReviewAction.SUBMIT && plan.State__c == READY)
            || (action == ReviewAction.APPROVE && plan.State__c == SUBMITTED);
        if (plan.State__c == STALE || plan.Proposed_Priority__c != journal.priority.Before_Value__c
            || plan.Expected_Priority__c != journal.priority.After_Value__c
            || plan.Expected_Revision__c != journal.priority.After_Revision__c
            || !matchesCase(ticket, compound, plan.Expected_Priority__c, plan.Expected_Revision__c)
            || (compound && (plan.Proposed_Task_Due_Date__c != journal.originalDueDate
                || plan.Expected_Task_Due_Date__c != journal.updatedDueDate
                || plan.Expected_Task_Revision__c != journal.dueDate.After_Revision__c
                || !matchesTask(followUp, ticket.Id, plan.Expected_Task_Due_Date__c, plan.Expected_Task_Revision__c)))) {
            return block(plan, view, STALE, compound ? COMPOUND_NEWER_EDIT : NEWER_EDIT, transitionsPlan, records);
        }
        if (plan.State__c == EXPIRED || System.now() >= view.expiresAt) {
            return block(plan, view, EXPIRED, 'This review expired. Create a new recovery preview.', transitionsPlan, records);
        }
        if (plan.State__c == READY && requester) {
            view.status = READY;
            view.canSubmit = true;
            view.message = 'Review the proposed changes and submit the plan to a different supervisor.';
            if (action == ReviewAction.SUBMIT) {
                Id assignee = records.findSupervisor(supervisorUsername, actor);
                if (assignee == null) {
                    view.message = 'Enter the Salesforce username of a different active user with the Case Recovery Supervisor permission set.';
                    return view;
                }
                records.save(new Recovery_Plan__c(
                    Id = plan.Id, State__c = SUBMITTED, Assigned_Reviewer__c = assignee, Submitted_At__c = System.now()
                ));
                Recovery_Plan__c saved = records.receipt(plan.Id);
                view.status = SUBMITTED;
                view.canSubmit = false;
                view.assignedReviewer = saved.Assigned_Reviewer__r.Name;
                view.submittedAt = saved.Submitted_At__c;
                view.message = 'Submitted for supervisor review. Share the recovery plan number with your assigned reviewer.';
            }
        } else if (plan.State__c == SUBMITTED) {
            if (action == ReviewAction.APPROVE) {
                return restore(plan, ticket, followUp, view, actor, records);
            }
            view.status = SUBMITTED;
            view.canApprove = !requester && supervisor && plan.Assigned_Reviewer__c == actor;
            view.message = view.canApprove ? 'Confirm the reviewed changes to restore them together.'
                : 'Waiting for the assigned supervisor to approve.';
        }
        return view;
    }

    private static CasePriorityRecoveryView block(Recovery_Plan__c plan, CasePriorityRecoveryView view,
        String state, String message, Boolean transitionsPlan, PlanRecords records) {
        if (transitionsPlan) {
            records.save(new Recovery_Plan__c(Id = plan.Id, State__c = state));
        }
        view.status = state;
        view.message = message;
        return view;
    }

    private static CasePriorityRecoveryView restore(Recovery_Plan__c plan, Case ticket, Task followUp,
        CasePriorityRecoveryView view, Id reviewer, PlanRecords records) {
        Boolean compound = followUp != null;
        Savepoint checkpoint = Database.setSavepoint();
        try {
            update as user new Case(Id = ticket.Id, Priority = plan.Proposed_Priority__c);
            Id caseId = ticket.Id;
            Task verifiedTask;
            if (compound) {
                Id taskId = followUp.Id;
                update as user new Task(Id = taskId, ActivityDate = plan.Proposed_Task_Due_Date__c);
                verifiedTask = [
                    SELECT WhatId, IsClosed, IsRecurrence, ActivityDate, Compound_Revision__c
                    FROM Task WHERE Id = :taskId WITH USER_MODE
                ];
                if (!matchesTask(verifiedTask, caseId, plan.Proposed_Task_Due_Date__c, plan.Expected_Task_Revision__c + 1)) {
                    throw new AuraHandledException('The restored Task due date or revision could not be verified.');
                }
            }
            Case verifiedCase = [
                SELECT Priority, Priority_Revision__c, Compound_Revision__c FROM Case WHERE Id = :caseId WITH USER_MODE
            ];
            if (!matchesCase(verifiedCase, compound, plan.Proposed_Priority__c, plan.Expected_Revision__c + 1)) {
                throw new AuraHandledException('The restored Case priority or revision could not be verified.');
            }
            Decimal restoredCaseRevision = caseRevision(verifiedCase, compound);
            Decimal restoredTaskRevision = compound ? verifiedTask.Compound_Revision__c : null;
            records.save(new Recovery_Plan__c(
                Id = plan.Id, State__c = RESTORED, Approved_By__c = reviewer, Approved_At__c = System.now(),
                Restored_Revision__c = restoredCaseRevision, Restored_Task_Revision__c = restoredTaskRevision
            ));
            Recovery_Plan__c receipt = records.receipt(plan.Id);
            view.approvedAt = receipt.Approved_At__c;
            view.approvedBy = receipt.Approved_By__r.Name;
            view.status = RESTORED;
            view.message = 'Case priority restored to ' + verifiedCase.Priority + '.';
            view.currentPriority = verifiedCase.Priority;
            view.currentRevision = restoredCaseRevision;
            view.restoredRevision = restoredCaseRevision;
            if (compound) {
                view.message += ' Task due date restored to ' + String.valueOf(verifiedTask.ActivityDate) + '.';
                view.currentTaskDueDate = verifiedTask.ActivityDate;
                view.currentTaskRevision = restoredTaskRevision;
                view.restoredTaskRevision = restoredTaskRevision;
            }
            return view;
        } catch (Exception failure) {
            Database.rollback(checkpoint);
            throw new AuraHandledException('Salesforce could not save the restore and its recovery receipt.');
        }
    }

    private static Boolean canReview() {
        return FeatureManagement.checkPermission('Review_Case_Priority_Recovery')
            && Schema.sObjectType.Case.isUpdateable()
            && Schema.sObjectType.Case.fields.Priority.isUpdateable()
            && Schema.sObjectType.Case.fields.Priority_Revision__c.isAccessible()
            && Schema.sObjectType.Case.fields.Compound_Revision__c.isAccessible()
            && Schema.sObjectType.Agent_Action_Run__c.isAccessible()
            && Schema.sObjectType.Agent_Action_Change__c.isAccessible()
            && Schema.sObjectType.Agent_Action_Change__c.fields.Before_Value__c.isAccessible()
            && Schema.sObjectType.Agent_Action_Change__c.fields.Case__c.isAccessible()
            && Schema.sObjectType.Agent_Action_Change__c.fields.Task_Record_Id__c.isAccessible();
    }

    private static Decimal caseRevision(Case ticket, Boolean compound) {
        return compound ? ticket.Compound_Revision__c : ticket.Priority_Revision__c;
    }

    private static Boolean matchesCase(Case ticket, Boolean compound, String priority, Decimal revision) {
        return revision != null && ticket.Priority == priority && caseRevision(ticket, compound) == revision;
    }

    private static Boolean matchesTask(Task followUp, Id caseId, Date dueDate, Decimal revision) {
        return revision != null && EscalateCaseAndRescheduleTask.isOpenTaskForCase(followUp, caseId)
            && followUp.ActivityDate == dueDate && followUp.Compound_Revision__c == revision;
    }

    private static String normalize(String key) {
        return key.trim().toUpperCase();
    }
}
