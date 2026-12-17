public with sharing class CasePriorityRecovery {
    private static final String ESCALATION_OPERATION = 'EscalateCasePriority/v1';
    private static final Integer REVIEW_MINUTES = 15;
    private static final String READY = 'READY';
    private static final String STALE = 'STALE';
    private static final String EXPIRED = 'EXPIRED';
    private static final String RESTORED = 'RESTORED';
    private static final String UNAVAILABLE = 'UNAVAILABLE';
    private static final String NEWER_EDIT =
        'Recovery blocked. Case priority changed after the original action.';

    public class Request {
        @InvocableVariable(
            label='Original action run number'
            description='The exact run number from the case escalation journal, such as AR-0000.'
            required=true
        )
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

    @InvocableMethod(
        label='Preview Case Priority Recovery'
        description='Prepares a review of one previously journaled Case escalation. Does not update the Case.'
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

        Map<String, Agent_Action_Change__c> changesByRun = new Map<String, Agent_Action_Change__c>();
        Set<String> multipleChanges = new Set<String>();
        Set<Id> caseIds = new Set<Id>();
        for (Agent_Action_Change__c change : [
            SELECT Id, Case__c, Before_Value__c, After_Value__c, After_Revision__c, Action_Run__r.Name
            FROM Agent_Action_Change__c
            WHERE Action_Run__r.Name IN :runNumbers
            AND Action_Run__r.Operation__c = :ESCALATION_OPERATION
            AND Field_API_Name__c = 'Priority'
            WITH USER_MODE
        ]) {
            String key = normalize(change.Action_Run__r.Name);
            if (changesByRun.containsKey(key)) {
                multipleChanges.add(key);
            }
            changesByRun.put(key, change);
            if (change.Case__c != null) {
                caseIds.add(change.Case__c);
            }
        }
        Map<Id, Case> cases = new Map<Id, Case>([
            SELECT Id, CaseNumber, Priority, Priority_Revision__c
            FROM Case WHERE Id IN :caseIds
            WITH USER_MODE
        ]);
        Map<String, Recovery_Plan__c> plansByRun = new Map<String, Recovery_Plan__c>();
        for (Integer i = 0; i < requests.size(); i++) {
            Result result = results[i];
            if (result.status != null) {
                continue;
            }
            String key = normalize(requests[i].runNumber);
            Agent_Action_Change__c change = changesByRun.get(key);
            Case ticket = change == null ? null : cases.get(change.Case__c);
            if (ticket == null || multipleChanges.contains(key)
                || String.isBlank(change.Before_Value__c) || change.Before_Value__c == change.After_Value__c) {
                result.status = UNAVAILABLE;
                result.message = 'This run does not identify one accessible, recoverable Case priority change.';
            } else if (!matchesSnapshot(ticket, change.After_Value__c, change.After_Revision__c)) {
                result.status = STALE;
                result.message = NEWER_EDIT;
            } else if (!plansByRun.containsKey(key)) {
                plansByRun.put(key, new Recovery_Plan__c(
                    Case__c = ticket.Id,
                    Original_Change__c = change.Id,
                    Expected_Priority__c = change.After_Value__c,
                    Proposed_Priority__c = change.Before_Value__c,
                    Expected_Revision__c = change.After_Revision__c,
                    State__c = READY
                ));
            }
        }
        if (plansByRun.isEmpty()) {
            return results;
        }

        // The caller cannot write plans directly. The case and journal above were read in user mode.
        List<Recovery_Plan__c> plans = plansByRun.values();
        insert as system plans;
        Set<Id> planIds = new Map<Id, Recovery_Plan__c>(plans).keySet();
        Map<Id, Recovery_Plan__c> savedPlans = new Map<Id, Recovery_Plan__c>([
            SELECT Id, Name FROM Recovery_Plan__c WHERE Id IN :planIds
            WITH SYSTEM_MODE
        ]);
        for (Integer i = 0; i < requests.size(); i++) {
            Result result = results[i];
            if (result.status != null) {
                continue;
            }
            String key = normalize(requests[i].runNumber);
            Recovery_Plan__c plan = plansByRun.get(key);
            Case ticket = cases.get(plan.Case__c);
            result.status = READY;
            result.planNumber = savedPlans.get(plan.Id).Name;
            result.reviewUrl = URL.getOrgDomainUrl().toExternalForm()
                + '/lightning/cmp/c__casePriorityRecovery?c__planNumber='
                + EncodingUtil.urlEncode(result.planNumber, 'UTF-8');
            result.message = 'Review ' + result.planNumber + ' for ' + key + ' proposes restoring Case '
                + ticket.CaseNumber + ' from ' + plan.Expected_Priority__c + ' to '
                + plan.Proposed_Priority__c + '. Open the review page to approve.';
        }
        return results;
    }

    @AuraEnabled
    public static CasePriorityRecoveryView loadReview(String planNumber) {
        return review(planNumber, false);
    }

    @AuraEnabled
    public static CasePriorityRecoveryView approveRecovery(String planNumber) {
        return review(planNumber, true);
    }

    private static CasePriorityRecoveryView review(String planNumber, Boolean approving) {
        CasePriorityRecoveryView view = new CasePriorityRecoveryView();
        view.status = UNAVAILABLE;
        view.message = 'This recovery plan is unavailable to the current user.';
        view.canApprove = false;
        if (!canReview() || String.isBlank(planNumber)) {
            return view;
        }

        Id reviewer = UserInfo.getUserId();
        Map<String, Object> planBinds = new Map<String, Object>{
            'number' => normalize(planNumber), 'reviewer' => reviewer
        };
        String lockSuffix = approving ? ' FOR UPDATE' : '';
        List<Recovery_Plan__c> plans = Database.queryWithBinds(
            'SELECT Id, Name, CreatedDate, Case__c, Original_Change__c, State__c, Expected_Priority__c, '
            + 'Proposed_Priority__c, Expected_Revision__c, Approved_At__c, Restored_Revision__c '
            + 'FROM Recovery_Plan__c WHERE Name = :number AND CreatedById = :reviewer' + lockSuffix,
            planBinds, AccessLevel.SYSTEM_MODE
        );
        if (plans.size() != 1) {
            return view;
        }
        Recovery_Plan__c plan = plans[0];
        List<Agent_Action_Change__c> source = Database.queryWithBinds(
            'SELECT Case__c, Before_Value__c, After_Value__c, After_Revision__c, Action_Run__r.Name '
            + 'FROM Agent_Action_Change__c WHERE Id = :changeId '
            + 'AND Action_Run__r.Operation__c = :operation AND Field_API_Name__c = \'Priority\'' + lockSuffix,
            new Map<String, Object>{ 'changeId' => plan.Original_Change__c, 'operation' => ESCALATION_OPERATION },
            AccessLevel.USER_MODE
        );
        List<Case> cases = Database.queryWithBinds(
            'SELECT Id, CaseNumber, Priority, Priority_Revision__c FROM Case WHERE Id = :caseId' + lockSuffix,
            new Map<String, Object>{ 'caseId' => plan.Case__c }, AccessLevel.USER_MODE
        );
        if (source.size() != 1 || cases.size() != 1 || source[0].Case__c != cases[0].Id) {
            return view;
        }

        Agent_Action_Change__c change = source[0];
        Case ticket = cases[0];
        view.planNumber = plan.Name;
        view.runNumber = change.Action_Run__r.Name;
        view.caseNumber = ticket.CaseNumber;
        view.currentPriority = ticket.Priority;
        view.currentRevision = ticket.Priority_Revision__c;
        view.proposedPriority = plan.Proposed_Priority__c;
        view.expectedRevision = plan.Expected_Revision__c;
        view.expiresAt = plan.CreatedDate.addMinutes(REVIEW_MINUTES);
        if (plan.State__c == RESTORED) {
            view.status = RESTORED;
            view.message = 'This recovery already restored the Case priority.';
            view.approvedAt = plan.Approved_At__c;
            view.restoredRevision = plan.Restored_Revision__c;
            return view;
        }
        if (plan.State__c == STALE || plan.Proposed_Priority__c != change.Before_Value__c
            || plan.Expected_Priority__c != change.After_Value__c
            || plan.Expected_Revision__c != change.After_Revision__c
            || !matchesSnapshot(ticket, plan.Expected_Priority__c, plan.Expected_Revision__c)) {
            return block(plan, view, STALE, NEWER_EDIT, approving);
        }
        if (plan.State__c == EXPIRED || System.now() >= view.expiresAt) {
            return block(plan, view, EXPIRED, 'This review expired. Create a new recovery preview.', approving);
        }
        if (plan.State__c != READY) {
            return view;
        }
        if (!approving) {
            view.status = READY;
            view.canApprove = true;
            view.message = 'Review the proposed priority and approve to restore it.';
            return view;
        }
        return restore(plan, ticket, view, reviewer);
    }

    private static CasePriorityRecoveryView block(Recovery_Plan__c plan, CasePriorityRecoveryView view,
        String state, String message, Boolean approving) {
        if (approving && plan.State__c == READY) {
            update as system new Recovery_Plan__c(Id = plan.Id, State__c = state);
        }
        view.status = state;
        view.message = message;
        return view;
    }

    private static CasePriorityRecoveryView restore(Recovery_Plan__c plan, Case ticket,
        CasePriorityRecoveryView view, Id reviewer) {
        Savepoint checkpoint = Database.setSavepoint();
        try {
            update as user new Case(Id = ticket.Id, Priority = plan.Proposed_Priority__c);
            Id caseId = ticket.Id;
            Case verifiedCase = [
                SELECT Priority, Priority_Revision__c FROM Case WHERE Id = :caseId WITH USER_MODE
            ];
            if (!matchesSnapshot(verifiedCase, plan.Proposed_Priority__c, plan.Expected_Revision__c + 1)) {
                throw new AuraHandledException('The restored Case priority or revision could not be verified.');
            }
            Datetime approvedAt = System.now();
            update as system new Recovery_Plan__c(
                Id = plan.Id,
                State__c = RESTORED,
                Approved_By__c = reviewer,
                Approved_At__c = approvedAt,
                Restored_Revision__c = verifiedCase.Priority_Revision__c
            );
            Id planId = plan.Id;
            Recovery_Plan__c receipt = [
                SELECT Approved_At__c FROM Recovery_Plan__c WHERE Id = :planId WITH SYSTEM_MODE
            ];
            view.approvedAt = receipt.Approved_At__c;
            view.status = RESTORED;
            view.message = 'Case priority restored to ' + verifiedCase.Priority + '.';
            view.currentPriority = verifiedCase.Priority;
            view.currentRevision = verifiedCase.Priority_Revision__c;
            view.restoredRevision = verifiedCase.Priority_Revision__c;
            return view;
        } catch (Exception failure) {
            Database.rollback(checkpoint);
            throw new AuraHandledException('Salesforce could not save the priority and its recovery receipt.');
        }
    }

    private static Boolean canReview() {
        return FeatureManagement.checkPermission('Review_Case_Priority_Recovery')
            && Schema.sObjectType.Case.isUpdateable()
            && Schema.sObjectType.Case.fields.Priority.isUpdateable()
            && Schema.sObjectType.Case.fields.Priority_Revision__c.isAccessible()
            && Schema.sObjectType.Agent_Action_Run__c.isAccessible()
            && Schema.sObjectType.Agent_Action_Change__c.isAccessible()
            && Schema.sObjectType.Agent_Action_Change__c.fields.Before_Value__c.isAccessible()
            && Schema.sObjectType.Agent_Action_Change__c.fields.Case__c.isAccessible();
    }

    private static Boolean matchesSnapshot(Case ticket, String priority, Decimal revision) {
        return revision != null && ticket.Priority == priority && ticket.Priority_Revision__c == revision;
    }

    private static String normalize(String key) {
        return key.trim().toUpperCase();
    }
}
