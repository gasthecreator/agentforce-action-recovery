public with sharing class EscalateCasePriority {
    private static final String TARGET_PRIORITY = 'High';
    private static final String OPERATION = 'EscalateCasePriority/v1';

    public class Request {
        @InvocableVariable(
            label='Case number'
            description='The exact Salesforce Case number, including leading zeros.'
            required=true
        )
        public String caseNumber;
    }

    public class Result {
        @InvocableVariable(label='Case number')
        public String caseNumber;

        @InvocableVariable(label='Outcome')
        public String status;

        @InvocableVariable(label='Result message')
        public String message;

        @InvocableVariable(label='Previous priority')
        public String previousPriority;

        @InvocableVariable(label='Current priority')
        public String currentPriority;

        @InvocableVariable(label='Action run number')
        public String runNumber;
    }

    @InvocableMethod(
        label='Escalate Case Priority'
        description='Sets one Case to High priority and journals the exact change. Confirm before running.'
    )
    public static List<Result> escalate(List<Request> requests) {
        List<Result> results = new List<Result>();
        if (requests == null || requests.isEmpty()) {
            return results;
        }

        Boolean canEscalate = FeatureManagement.checkPermission('Run_Case_Priority_Escalation')
            && Schema.sObjectType.Case.isUpdateable()
            && Schema.sObjectType.Case.fields.Priority.isUpdateable()
            && Schema.sObjectType.Case.fields.Priority_Revision__c.isAccessible();
        Map<String, Result> requestsByNumber = new Map<String, Result>();
        for (Request request : requests) {
            Result result = new Result();
            results.add(result);
            if (!canEscalate) {
                result.status = 'NOT_AUTHORIZED';
                result.message = 'You do not have permission to run this escalation action.';
            } else if (request == null || String.isBlank(request.caseNumber)) {
                result.status = 'CASE_NUMBER_REQUIRED';
                result.message = 'Enter the exact Salesforce Case number.';
            } else {
                result.caseNumber = request.caseNumber.trim();
                String key = result.caseNumber.toUpperCase();
                if (requestsByNumber.containsKey(key)) {
                    result.status = 'DUPLICATE_INPUT';
                    result.message = 'This Case was already requested in this action call.';
                } else {
                    requestsByNumber.put(key, result);
                }
            }
        }
        if (requestsByNumber.isEmpty()) {
            return results;
        }

        Set<String> caseNumbers = requestsByNumber.keySet();
        Map<String, Case> casesByNumber = new Map<String, Case>();
        Set<String> ambiguousNumbers = new Set<String>();
        for (Case record : [
            SELECT Id, CaseNumber, Priority, Priority_Revision__c
            FROM Case
            WHERE CaseNumber IN :caseNumbers
            WITH USER_MODE
            FOR UPDATE
        ]) {
            String key = record.CaseNumber.toUpperCase();
            if (casesByNumber.containsKey(key)) {
                ambiguousNumbers.add(key);
            }
            casesByNumber.put(key, record);
        }

        Map<Id, Case> beforeById = new Map<Id, Case>();
        Map<Id, Result> resultsByCase = new Map<Id, Result>();
        for (String key : caseNumbers) {
            Case record = casesByNumber.get(key);
            Result result = requestsByNumber.get(key);
            if (record == null || ambiguousNumbers.contains(key)) {
                result.status = 'CASE_UNAVAILABLE';
                result.message = 'The Case number did not identify a single accessible record.';
            } else if (record.Priority == TARGET_PRIORITY) {
                result.caseNumber = record.CaseNumber;
                result.previousPriority = record.Priority;
                result.currentPriority = record.Priority;
                result.status = 'ALREADY_HIGH';
                result.message = 'Case ' + record.CaseNumber + ' is already High. No change was recorded.';
            } else {
                beforeById.put(record.Id, record);
                resultsByCase.put(record.Id, result);
            }
        }

        if (!beforeById.isEmpty()) {
            saveChanges(beforeById, resultsByCase);
        }
        return results;
    }

    private static void saveChanges(Map<Id, Case> beforeById, Map<Id, Result> resultsByCase) {
        List<Id> caseIds = new List<Id>(beforeById.keySet());
        List<Case> updates = new List<Case>();
        for (Id caseId : caseIds) {
            updates.add(new Case(Id = caseId, Priority = TARGET_PRIORITY));
        }

        Savepoint checkpoint = Database.setSavepoint();
        try {
            Database.update(updates, true, AccessLevel.USER_MODE);
            Map<Id, Case> afterById = new Map<Id, Case>([
                SELECT Id, Priority, Priority_Revision__c
                FROM Case
                WHERE Id IN :caseIds
                WITH USER_MODE
            ]);
            List<Agent_Action_Run__c> runs = new List<Agent_Action_Run__c>();
            for (Id caseId : caseIds) {
                Case updatedCase = afterById.get(caseId);
                Decimal originalRevision = beforeById.get(caseId).Priority_Revision__c ?? 0;
                if (updatedCase == null || updatedCase.Priority != TARGET_PRIORITY
                    || updatedCase.Priority_Revision__c == null
                    || updatedCase.Priority_Revision__c <= originalRevision) {
                    throw new EscalationException('Unable to verify the Case update.');
                }
                runs.add(new Agent_Action_Run__c(Operation__c = OPERATION));
            }

            // The caller can edit the Case in user mode. Only this action creates its journal.
            Database.insert(runs, true, AccessLevel.SYSTEM_MODE);
            List<Agent_Action_Change__c> changes = new List<Agent_Action_Change__c>();
            Set<Id> runIds = new Set<Id>();
            for (Integer i = 0; i < caseIds.size(); i++) {
                Id caseId = caseIds[i];
                Case original = beforeById.get(caseId);
                Case updatedCase = afterById.get(caseId);
                Id runId = runs[i].Id;
                runIds.add(runId);
                changes.add(new Agent_Action_Change__c(
                    Action_Run__c = runId,
                    Case__c = caseId,
                    Case_Number__c = original.CaseNumber,
                    Field_API_Name__c = 'Priority',
                    Before_Value__c = original.Priority,
                    After_Value__c = updatedCase.Priority,
                    After_Revision__c = updatedCase.Priority_Revision__c
                ));
            }
            Database.insert(changes, true, AccessLevel.SYSTEM_MODE);
            Map<Id, Agent_Action_Run__c> savedRuns = new Map<Id, Agent_Action_Run__c>([
                SELECT Id, Name
                FROM Agent_Action_Run__c
                WHERE Id IN :runIds
                WITH SYSTEM_MODE
            ]);

            for (Integer i = 0; i < caseIds.size(); i++) {
                Id caseId = caseIds[i];
                Result result = resultsByCase.get(caseId);
                result.status = 'UPDATED';
                result.caseNumber = beforeById.get(caseId).CaseNumber;
                result.previousPriority = beforeById.get(caseId).Priority;
                result.currentPriority = afterById.get(caseId).Priority;
                result.runNumber = savedRuns.get(runs[i].Id).Name;
                String beforeLabel = result.previousPriority ?? '(blank)';
                result.message = 'Updated Case ' + result.caseNumber + ' from ' + beforeLabel
                    + ' to ' + result.currentPriority + '. Journal run ' + result.runNumber + '.';
            }
        } catch (Exception failure) {
            Database.rollback(checkpoint);
            throw new EscalationException(
                'Salesforce could not save the verified priority change and its journal. No Case changes were saved.'
            );
        }
    }

    private class EscalationException extends Exception {}
}
