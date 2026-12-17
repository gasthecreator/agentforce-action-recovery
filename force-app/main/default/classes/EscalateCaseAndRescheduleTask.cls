public with sharing class EscalateCaseAndRescheduleTask {
    public static final String OPERATION = 'EscalateCaseAndRescheduleTask/v1';
    private static final String HIGH = 'High';

    public class Request {
        @InvocableVariable(label='Case number' description='Exact Case number, including leading zeros.' required=true)
        public String caseNumber;

        @InvocableVariable(label='Follow-up Task ID' description='Exact Salesforce record ID of the related open Task.' required=true)
        public String taskId;

        @InvocableVariable(label='New Task due date' description='Explicit new due date in YYYY-MM-DD format.' required=true)
        public String dueDate;
    }

    public class Result {
        @InvocableVariable(label='Outcome')
        public String status;
        @InvocableVariable(label='Result message')
        public String message;
        @InvocableVariable(label='Action run number')
        public String runNumber;
    }

    private class Change {
        String caseNumber;
        Id taskId;
        Date newDueDate;
        Result result;
        Case beforeCase;
        Task beforeTask;
    }

    @InvocableMethod(
        label='Escalate Case and Reschedule Task'
        description='Raises one Case to High and reschedules its specified follow-up Task in one transaction. Confirm both changes first.'
    )
    public static List<Result> run(List<Request> requests) {
        List<Result> results = new List<Result>();
        if (requests == null || requests.isEmpty()) {
            return results;
        }
        Boolean allowed = FeatureManagement.checkPermission('Run_Case_Priority_Escalation')
            && Schema.sObjectType.Case.isUpdateable()
            && Schema.sObjectType.Case.fields.Priority.isUpdateable()
            && Schema.sObjectType.Case.fields.Compound_Revision__c.isAccessible()
            && canUpdateTask();
        List<Change> candidates = new List<Change>();
        Set<String> caseNumbers = new Set<String>();
        Set<Id> taskIds = new Set<Id>();
        for (Request request : requests) {
            Result result = new Result();
            results.add(result);
            if (!allowed) {
                reject(result, 'NOT_AUTHORIZED', 'You need permission to change both the Case priority and the Task due date.');
                continue;
            }
            Change change = parseRequest(request, result);
            if (change != null) {
                candidates.add(change);
                caseNumbers.add(change.caseNumber);
                taskIds.add(change.taskId);
            }
        }
        if (candidates.isEmpty()) {
            return results;
        }

        // Both forward and recovery actions lock Cases before Tasks.
        Map<String, Case> cases = new Map<String, Case>();
        Set<String> ambiguousCases = new Set<String>();
        for (Case ticket : [
            SELECT Id, CaseNumber, Priority, Compound_Revision__c FROM Case
            WHERE CaseNumber IN :caseNumbers WITH USER_MODE FOR UPDATE
        ]) {
            String caseNumber = ticket.CaseNumber.toUpperCase();
            if (cases.containsKey(caseNumber)) {
                ambiguousCases.add(caseNumber);
            }
            cases.put(caseNumber, ticket);
        }
        Map<Id, Task> tasks = new Map<Id, Task>([
            SELECT Id, WhatId, IsClosed, IsRecurrence, ActivityDate, Compound_Revision__c FROM Task
            WHERE Id IN :taskIds WITH USER_MODE FOR UPDATE
        ]);
        List<Change> ready = new List<Change>();
        Set<Id> requestedCases = new Set<Id>();
        for (Change change : candidates) {
            change.beforeCase = cases.get(change.caseNumber);
            change.beforeTask = tasks.get(change.taskId);
            if (change.beforeCase == null || ambiguousCases.contains(change.caseNumber)
                || !isOpenTaskForCase(change.beforeTask, change.beforeCase.Id)) {
                reject(change.result, 'UNAVAILABLE', 'Select an accessible Case and one open, non-recurring Task related to it.');
            } else if (change.beforeCase.Priority == HIGH || String.isBlank(change.beforeCase.Priority)
                || change.beforeTask.ActivityDate == null || change.beforeTask.ActivityDate == change.newDueDate) {
                reject(change.result, 'NO_CHANGE', 'The pair requires a Case below High and a scheduled Task with a different due date.');
            } else if (requestedCases.contains(change.beforeCase.Id)) {
                reject(change.result, 'DUPLICATE_INPUT', 'This Case already has a valid request in this action call.');
            } else {
                ready.add(change);
                requestedCases.add(change.beforeCase.Id);
            }
        }
        if (!ready.isEmpty()) {
            saveChanges(ready);
        }
        return results;
    }

    public static Boolean canUpdateTask() {
        return Schema.sObjectType.Task.isUpdateable()
            && Schema.sObjectType.Task.fields.ActivityDate.isUpdateable()
            && Schema.sObjectType.Task.fields.Compound_Revision__c.isAccessible();
    }

    public static Boolean isOpenTaskForCase(Task followUp, Id caseId) {
        return followUp != null && followUp.WhatId == caseId && !followUp.IsClosed && !followUp.IsRecurrence;
    }

    private static Change parseRequest(Request request, Result result) {
        if (request != null && !String.isBlank(request.caseNumber) && !String.isBlank(request.taskId)
            && request.dueDate != null && Pattern.matches('[0-9]{4}-[0-9]{2}-[0-9]{2}', request.dueDate)) {
            try {
                Id taskId = Id.valueOf(request.taskId.trim());
                if (taskId.getSObjectType() == Task.SObjectType) {
                    Change change = new Change();
                    change.caseNumber = request.caseNumber.trim().toUpperCase();
                    change.taskId = taskId;
                    change.newDueDate = Date.valueOf(request.dueDate);
                    if (String.valueOf(change.newDueDate) == request.dueDate) {
                        change.result = result;
                        return change;
                    }
                }
            } catch (Exception invalidInput) {
                // Invalid IDs and dates produce the same input message.
            }
        }
        reject(result, 'INVALID_INPUT', 'Enter the exact Case number, Task record ID, and a valid due date as YYYY-MM-DD.');
        return null;
    }

    private static void saveChanges(List<Change> changes) {
        List<Case> caseUpdates = new List<Case>();
        List<Task> taskUpdates = new List<Task>();
        List<Agent_Action_Run__c> runs = new List<Agent_Action_Run__c>();
        for (Change change : changes) {
            caseUpdates.add(new Case(Id = change.beforeCase.Id, Priority = HIGH));
            taskUpdates.add(new Task(Id = change.beforeTask.Id, ActivityDate = change.newDueDate));
            runs.add(new Agent_Action_Run__c(Operation__c = OPERATION));
        }
        Set<Id> caseIds = new Map<Id, Case>(caseUpdates).keySet();
        Set<Id> taskIds = new Map<Id, Task>(taskUpdates).keySet();
        Savepoint checkpoint = Database.setSavepoint();
        try {
            update as user caseUpdates;
            update as user taskUpdates;
            Map<Id, Case> savedCases = new Map<Id, Case>([
                SELECT Id, Priority, Compound_Revision__c FROM Case WHERE Id IN :caseIds WITH USER_MODE
            ]);
            Map<Id, Task> savedTasks = new Map<Id, Task>([
                SELECT Id, WhatId, IsClosed, IsRecurrence, ActivityDate, Compound_Revision__c FROM Task
                WHERE Id IN :taskIds WITH USER_MODE
            ]);
            insert as system runs;
            List<Agent_Action_Change__c> journal = new List<Agent_Action_Change__c>();
            for (Integer index = 0; index < changes.size(); index++) {
                Change change = changes[index];
                Case savedCase = savedCases.get(change.beforeCase.Id);
                Task savedTask = savedTasks.get(change.beforeTask.Id);
                if (savedCase == null || savedCase.Priority != HIGH
                    || savedCase.Compound_Revision__c != (change.beforeCase.Compound_Revision__c ?? 0) + 1
                    || !isOpenTaskForCase(savedTask, savedCase.Id) || savedTask.ActivityDate != change.newDueDate
                    || savedTask.Compound_Revision__c != (change.beforeTask.Compound_Revision__c ?? 0) + 1) {
                    throw new CompoundActionException('The saved Case and Task did not match the requested changes.');
                }
                Id runId = runs[index].Id;
                journal.add(journalLine(runId, change.beforeCase, null, 'Priority',
                    change.beforeCase.Priority, savedCase.Priority, savedCase.Compound_Revision__c));
                journal.add(journalLine(runId, change.beforeCase, savedTask.Id, 'ActivityDate',
                    String.valueOf(change.beforeTask.ActivityDate), String.valueOf(savedTask.ActivityDate),
                    savedTask.Compound_Revision__c));
            }
            insert as system journal;
            Set<Id> runIds = new Map<Id, Agent_Action_Run__c>(runs).keySet();
            Map<Id, Agent_Action_Run__c> receipts = new Map<Id, Agent_Action_Run__c>([
                SELECT Id, Name FROM Agent_Action_Run__c WHERE Id IN :runIds WITH SYSTEM_MODE
            ]);
            for (Integer index = 0; index < changes.size(); index++) {
                Change change = changes[index];
                change.result.status = 'UPDATED';
                change.result.runNumber = receipts.get(runs[index].Id).Name;
                change.result.message = 'Raised Case ' + change.beforeCase.CaseNumber + ' from '
                    + change.beforeCase.Priority + ' to High. Rescheduled its Task from '
                    + String.valueOf(change.beforeTask.ActivityDate) + ' to ' + String.valueOf(change.newDueDate)
                    + '. Journal run ' + change.result.runNumber + '.';
            }
        } catch (Exception failure) {
            Database.rollback(checkpoint);
            for (Change change : changes) {
                reject(change.result, 'SAVE_FAILED', 'Salesforce could not save both changes and the journal. Neither record was changed.');
            }
        }
    }

    private static Agent_Action_Change__c journalLine(Id runId, Case ticket, Id taskId, String field,
        String beforeValue, String afterValue, Decimal revision) {
        return new Agent_Action_Change__c(
            Action_Run__c = runId, Case__c = ticket.Id, Case_Number__c = ticket.CaseNumber,
            Task_Record_Id__c = taskId, Field_API_Name__c = field,
            Before_Value__c = beforeValue, After_Value__c = afterValue, After_Revision__c = revision
        );
    }

    private static void reject(Result result, String status, String message) {
        result.status = status;
        result.message = message;
        result.runNumber = null;
    }

    private class CompoundActionException extends Exception {}
}
