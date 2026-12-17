@IsTest
private class CasePriorityRecoveryTest {
    @TestSetup
    static void createReviewers() {
        Id adminProfile = UserInfo.getProfileId();
        Id standardProfile = [SELECT Id FROM Profile WHERE Name = 'Standard User' WITH SYSTEM_MODE LIMIT 1].Id;
        List<User> users = new List<User>{
            fixtureUser('recvone', adminProfile), fixtureUser('recvtwo', adminProfile),
            fixtureUser('recvoth', adminProfile), fixtureUser('recvbase', adminProfile),
            fixtureUser('recvstd', standardProfile)
        };
        Set<String> names = new Set<String>{
            'Case_Priority_Escalation', 'Case_Priority_Journal_Read', 'Case_Priority_Recovery', 'Case_Recovery_Supervisor'
        };
        List<PermissionSet> permissions = [
            SELECT Id, Name FROM PermissionSet WHERE Name IN :names AND IsOwnedByProfile = false WITH SYSTEM_MODE
        ];
        System.assertEquals(4, permissions.size(), 'Install the escalation and recovery permission sets.');
        System.runAs(new User(Id = UserInfo.getUserId())) {
            insert as system users;
            List<PermissionSetAssignment> grants = new List<PermissionSetAssignment>();
            for (User reviewer : users) {
                for (PermissionSet permission : permissions) {
                    if ((permission.Name == 'Case_Recovery_Supervisor' && reviewer.Alias == 'recvbase')
                        || (permission.Name == 'Case_Priority_Escalation' && reviewer.Alias != 'recvone')) {
                        continue;
                    }
                    grants.add(new PermissionSetAssignment(AssigneeId = reviewer.Id, PermissionSetId = permission.Id));
                }
            }
            insert as system grants;
        }
    }

    @IsTest
    static void previewDoesNotWriteAndApprovedRecoveryIsIdempotent() {
        Id actor = reviewer('recvone').Id;
        System.runAs(new User(Id = actor)) {
            Case demo = freshCase();
            String run = escalate(demo);

            Test.startTest();
            CasePriorityRecovery.Result preview = prepare(run);
            System.assertEquals('READY', preview.status);
            System.assert(preview.reviewUrl.endsWith(preview.planNumber));
            CasePriorityRecoveryView review = CasePriorityRecovery.loadReview(preview.planNumber);
            System.assertEquals(false, review.canApprove);
            System.assertEquals(true, review.canSubmit);
            System.assertEquals(run, review.runNumber);
            System.assertEquals('Low', review.proposedPriority);
            assertPriority(demo.Id, 'High', 1);
            User supervisor = reviewer('recvtwo');
            submit(preview.planNumber, supervisor);
            assertPriority(demo.Id, 'High', 1);
            CasePriorityRecoveryView approved = approveAs(preview.planNumber, supervisor);
            CasePriorityRecoveryView repeat = approveAs(preview.planNumber, supervisor);
            Test.stopTest();

            System.assertEquals('RESTORED', approved.status);
            System.assertEquals('RESTORED', repeat.status);
            System.assertEquals(approved.approvedAt, repeat.approvedAt);
            System.assertEquals(2, repeat.restoredRevision);
            assertPriority(demo.Id, 'Low', 2);
            String planNumber = preview.planNumber;
            Recovery_Plan__c receipt = [
                SELECT Approved_By__c, Approved_At__c FROM Recovery_Plan__c
                WHERE Name = :planNumber WITH SYSTEM_MODE
            ];
            System.assertEquals(supervisor.Id, receipt.Approved_By__c);
            System.assertEquals(approved.approvedAt, receipt.Approved_At__c);
            System.assertEquals(1, [SELECT count() FROM Agent_Action_Change__c WITH SYSTEM_MODE]);
        }
    }

    @IsTest
    static void newerEditsBlockApprovalEvenWhenPriorityReturnsToHigh() {
        System.runAs(reviewer('recvone')) {
            Case demo = freshCase();
            String run = escalate(demo);
            CasePriorityRecovery.Result preview = prepare(run);
            System.assertEquals('READY', preview.status);
            User supervisor = reviewer('recvtwo');
            submit(preview.planNumber, supervisor);

            update as user new Case(Id = demo.Id, Priority = 'Medium');
            update as user new Case(Id = demo.Id, Priority = 'High');
            Test.startTest();
            CasePriorityRecoveryView rejected = approveAs(preview.planNumber, supervisor);
            CasePriorityRecovery.Result fresh = prepare(run);
            Test.stopTest();

            System.assertEquals('STALE', rejected.status);
            System.assertEquals(false, rejected.canApprove);
            System.assertEquals(1, rejected.expectedRevision);
            System.assertEquals(3, rejected.currentRevision);
            System.assertEquals(null, rejected.approvedAt);
            System.assertEquals('STALE', fresh.status);
            System.assertEquals(null, fresh.planNumber);
            assertPriority(demo.Id, 'High', 3);
        }
    }

    @IsTest
    static void unrelatedEditsSurviveAndAnotherPlanCannotRestoreTheSameChange() {
        System.runAs(reviewer('recvone')) {
            Case demo = freshCase();
            String run = escalate(demo);
            String first = prepare(run).planNumber;
            String second = prepare(run).planNumber;
            User supervisor = reviewer('recvtwo');
            submit(first, supervisor);
            submit(second, supervisor);
            update as user new Case(Id = demo.Id, Subject = 'Updated while the recovery was in review');

            Test.startTest();
            CasePriorityRecoveryView approved = approveAs(first, supervisor);
            CasePriorityRecoveryView rejected = approveAs(second, supervisor);
            Test.stopTest();

            System.assertEquals('RESTORED', approved.status);
            System.assertEquals('STALE', rejected.status);
            assertPriority(demo.Id, 'Low', 2);
            Case selected = [SELECT Subject FROM Case WHERE Id = :demo.Id WITH USER_MODE];
            System.assertEquals('Updated while the recovery was in review', selected.Subject);
        }
    }

    @IsTest
    static void onlyTheAssignedSupervisorCanOpenThePlanAndTheDeadlineStillApplies() {
        User first = reviewer('recvone');
        User second = reviewer('recvtwo');
        System.runAs(first) {
            Case demo = freshCase();
            String planNumber = prepare(escalate(demo)).planNumber;
            System.assertEquals('UNAVAILABLE', approveAs(planNumber, second).status, 'Drafts are private.');
            submit(planNumber, second);
            CasePriorityRecoveryView blocked = approveAs(planNumber, reviewer('recvoth'));
            System.assertEquals('UNAVAILABLE', blocked.status);
            System.assertEquals(null, blocked.caseNumber);
            Recovery_Plan__c plan = [SELECT Id FROM Recovery_Plan__c WHERE Name = :planNumber WITH SYSTEM_MODE];
            Test.setCreatedDate(plan.Id, System.now().addMinutes(-16));
            Test.startTest();
            CasePriorityRecoveryView expired = approveAs(planNumber, second);
            Test.stopTest();
            System.assertEquals('EXPIRED', expired.status);
            System.assertEquals(false, expired.canApprove);
            assertPriority(demo.Id, 'High', 1);
        }
    }

    @IsTest
    static void requesterCannotSelfAssignOrApproveEvenWithSupervisorPermission() {
        User requester = reviewer('recvone');
        User supervisor = reviewer('recvtwo');
        User ordinaryUser = reviewer('recvbase');
        User anotherSupervisor = reviewer('recvoth');
        System.runAs(requester) {
            Case demo = freshCase();
            String planNumber = prepare(escalate(demo)).planNumber;
            System.assert(FeatureManagement.checkPermission('Approve_Assigned_Case_Recovery'));
            Test.startTest();
            System.assertEquals('READY', CasePriorityRecovery.submitRecovery(planNumber, requester.Username).status);
            System.assertEquals('READY', CasePriorityRecovery.submitRecovery(planNumber, ordinaryUser.Username).status);
            submit(planNumber, supervisor);
            CasePriorityRecoveryView denied = CasePriorityRecovery.approveRecovery(planNumber);
            System.assertEquals('SELF_APPROVAL_BLOCKED', denied.status);
            System.assertEquals('SUBMITTED',
                CasePriorityRecovery.submitRecovery(planNumber, anotherSupervisor.Username).status);
            Test.stopTest();

            Recovery_Plan__c plan = [
                SELECT State__c, Assigned_Reviewer__c, Approved_At__c, Approved_By__c
                FROM Recovery_Plan__c WHERE Name = :planNumber WITH SYSTEM_MODE
            ];
            System.assertEquals('SUBMITTED', plan.State__c);
            System.assertEquals(supervisor.Id, plan.Assigned_Reviewer__c);
            System.assertEquals(null, plan.Approved_At__c);
            System.assertEquals(null, plan.Approved_By__c);
            assertPriority(demo.Id, 'High', 1);
        }
    }

    @IsTest
    static void unknownAndBlankRunsDoNotCreatePlans() {
        System.runAs(reviewer('recvone')) {
            Test.startTest();
            CasePriorityRecovery.Result missing = prepare('AR-not-a-run');
            CasePriorityRecovery.Result blank = prepare('');
            Test.stopTest();
            System.assertEquals('UNAVAILABLE', missing.status);
            System.assertEquals('RUN_NUMBER_REQUIRED', blank.status);
            System.assertEquals(0, [SELECT count() FROM Recovery_Plan__c WITH SYSTEM_MODE]);
        }
    }

    @IsTest
    static void oneApprovalRestoresCaseAndTaskAndReplayDoesNotWriteAgain() {
        System.runAs(reviewer('recvone')) {
            User supervisor = reviewer('recvstd');
            Case demo = freshCase(supervisor.Id);
            Date originalDue = Date.today().addDays(7);
            Date rescheduledDue = originalDue.addDays(3);
            Task followUp = freshTask(demo.Id, originalDue, supervisor.Id);
            String run = escalatePair(demo, followUp, rescheduledDue);
            Test.startTest();
            CasePriorityRecovery.Result preview = prepare(run);
            System.assertEquals('READY', preview.status, preview.message);
            CasePriorityRecoveryView review = CasePriorityRecovery.loadReview(preview.planNumber);
            System.assertEquals(false, review.canApprove);
            System.assertEquals(true, review.canSubmit);
            System.assertEquals(followUp.Id, review.taskId);
            System.assertEquals(rescheduledDue, review.currentTaskDueDate);
            System.assertEquals(originalDue, review.proposedTaskDueDate);
            assertPair(demo.Id, followUp.Id, 'High', rescheduledDue, 1, 1);
            submit(preview.planNumber, supervisor);
            CasePriorityRecoveryView restored;
            CasePriorityRecoveryView replay;
            System.runAs(supervisor) {
                System.assertEquals(0, [SELECT count() FROM Agent_Action_Run__c WHERE Name = :run WITH USER_MODE],
                    'Reviewing an assigned plan must not grant access to the underlying private journal.');
                CasePriorityRecoveryView pending = CasePriorityRecovery.loadReview(preview.planNumber);
                System.assertEquals(true, pending.canApprove, pending.message);
                System.assertEquals(false, pending.canSubmit);
                System.assertEquals(followUp.Id, pending.taskId);
                restored = CasePriorityRecovery.approveRecovery(preview.planNumber);
                replay = CasePriorityRecovery.approveRecovery(preview.planNumber);
            }
            Test.stopTest();

            System.assertEquals('RESTORED', restored.status);
            System.assertEquals('RESTORED', replay.status);
            System.assertEquals(restored.approvedAt, replay.approvedAt);
            System.assertEquals(2, replay.restoredRevision);
            System.assertEquals(2, replay.restoredTaskRevision);
            assertPair(demo.Id, followUp.Id, 'Low', originalDue, 2, 2);

            String planNumber = preview.planNumber;
            Recovery_Plan__c receipt = [
                SELECT CreatedById, Assigned_Reviewer__c, Submitted_At__c, Approved_By__c, Approved_At__c,
                    Restored_Revision__c, Restored_Task_Revision__c
                FROM Recovery_Plan__c WHERE Name = :planNumber WITH SYSTEM_MODE
            ];
            System.assertEquals(UserInfo.getUserId(), receipt.CreatedById);
            System.assertEquals(supervisor.Id, receipt.Assigned_Reviewer__c);
            System.assertEquals(supervisor.Id, receipt.Approved_By__c);
            System.assert(receipt.Submitted_At__c <= receipt.Approved_At__c);
            System.assertEquals(restored.approvedAt, receipt.Approved_At__c);
            System.assertEquals(2, receipt.Restored_Revision__c);
            System.assertEquals(2, receipt.Restored_Task_Revision__c);
            List<Agent_Action_Change__c> journal = [
                SELECT Field_API_Name__c, Before_Value__c, After_Value__c, After_Revision__c, Task_Record_Id__c
                FROM Agent_Action_Change__c WHERE Action_Run__r.Name = :run
                WITH SYSTEM_MODE ORDER BY Field_API_Name__c
            ];
            System.assertEquals(2, journal.size());
            System.assertEquals('ActivityDate', journal[0].Field_API_Name__c);
            System.assertEquals(String.valueOf(originalDue), journal[0].Before_Value__c);
            System.assertEquals(String.valueOf(rescheduledDue), journal[0].After_Value__c);
            System.assertEquals(String.valueOf(followUp.Id), journal[0].Task_Record_Id__c);
            System.assertEquals(1, journal[0].After_Revision__c);
            System.assertEquals('Priority', journal[1].Field_API_Name__c);
            System.assertEquals('Low', journal[1].Before_Value__c);
            System.assertEquals('High', journal[1].After_Value__c);
            System.assertEquals(1, journal[1].After_Revision__c);
        }
    }

    @IsTest
    static void newerCaseEditBlocksBothEvenWhenThePriorityIsUnchanged() {
        System.runAs(reviewer('recvone')) {
            Case demo = freshCase();
            Date originalDue = Date.today().addDays(7);
            Date rescheduledDue = originalDue.addDays(3);
            Task followUp = freshTask(demo.Id, originalDue);
            String run = escalatePair(demo, followUp, rescheduledDue);
            CasePriorityRecovery.Result preview = prepare(run);
            System.assertEquals('READY', preview.status, preview.message);
            submit(preview.planNumber, reviewer('recvtwo'));

            update as user new Case(Id = demo.Id, Subject = 'Newer Case edit');
            Test.startTest();
            assertBlockedPair(preview.planNumber);
            System.assertEquals('STALE', prepare(run).status);
            Test.stopTest();

            assertPair(demo.Id, followUp.Id, 'High', rescheduledDue, 2, 1);
            Case edited = [SELECT Subject FROM Case WHERE Id = :demo.Id WITH USER_MODE];
            System.assertEquals('Newer Case edit', edited.Subject);
        }
    }

    @IsTest
    static void newerTaskEditsBlockBothEvenWhenDueDateReturnsToReviewedValue() {
        System.runAs(reviewer('recvone')) {
            Case demo = freshCase();
            Date originalDue = Date.today().addDays(7);
            Date rescheduledDue = originalDue.addDays(3);
            Task followUp = freshTask(demo.Id, originalDue);
            String run = escalatePair(demo, followUp, rescheduledDue);
            CasePriorityRecovery.Result preview = prepare(run);
            System.assertEquals('READY', preview.status, preview.message);
            submit(preview.planNumber, reviewer('recvtwo'));

            update as user new Task(Id = followUp.Id, ActivityDate = rescheduledDue.addDays(1));
            update as user new Task(Id = followUp.Id, ActivityDate = rescheduledDue);
            Test.startTest();
            assertBlockedPair(preview.planNumber);
            System.assertEquals('STALE', prepare(run).status);
            Test.stopTest();

            assertPair(demo.Id, followUp.Id, 'High', rescheduledDue, 1, 3);
        }
    }

    @IsTest
    static void unrelatedTaskCannotBeRescheduledAndRetryCannotDuplicateACompoundRun() {
        System.runAs(reviewer('recvone')) {
            Case demo = freshCase();
            Case other = freshCase();
            Date originalDue = Date.today().addDays(7);
            Date rescheduledDue = originalDue.addDays(3);
            Task followUp = freshTask(other.Id, originalDue);
            System.assertEquals('UNAVAILABLE', requestPair(demo, followUp, rescheduledDue).status);
            assertPair(demo.Id, followUp.Id, 'Low', originalDue, 0, 0);
            escalatePair(other, followUp, rescheduledDue);
            System.assertEquals('NO_CHANGE', requestPair(other, followUp, rescheduledDue).status);
            System.assertEquals(1, [SELECT count() FROM Agent_Action_Run__c WITH SYSTEM_MODE]);
            System.assertEquals(2, [SELECT count() FROM Agent_Action_Change__c WITH SYSTEM_MODE]);
        }
    }

    private static void assertBlockedPair(String planNumber) {
        CasePriorityRecoveryView review = approveAs(planNumber, reviewer('recvtwo'));
        System.assertEquals('STALE', review.status);
        System.assertEquals(false, review.canApprove);
        Recovery_Plan__c plan = [
            SELECT State__c, Approved_At__c, Approved_By__c, Restored_Revision__c, Restored_Task_Revision__c
            FROM Recovery_Plan__c WHERE Name = :planNumber WITH SYSTEM_MODE
        ];
        System.assertEquals('STALE', plan.State__c);
        System.assertEquals(null, plan.Approved_At__c);
        System.assertEquals(null, plan.Approved_By__c);
        System.assertEquals(null, plan.Restored_Revision__c);
        System.assertEquals(null, plan.Restored_Task_Revision__c);
    }

    private static void assertPair(Id caseId, Id taskId, String priority, Date dueDate,
        Decimal caseRevision, Decimal taskRevision) {
        Case ticket = [SELECT Priority, Compound_Revision__c FROM Case WHERE Id = :caseId WITH USER_MODE];
        Task followUp = [SELECT ActivityDate, Compound_Revision__c FROM Task WHERE Id = :taskId WITH USER_MODE];
        System.assertEquals(priority, ticket.Priority);
        System.assertEquals(dueDate, followUp.ActivityDate);
        System.assertEquals(caseRevision, ticket.Compound_Revision__c);
        System.assertEquals(taskRevision, followUp.Compound_Revision__c);
    }

    private static Task freshTask(Id caseId, Date dueDate) {
        return freshTask(caseId, dueDate, UserInfo.getUserId());
    }

    private static Task freshTask(Id caseId, Date dueDate, Id ownerId) {
        Task followUp = new Task(
            WhatId = caseId, OwnerId = ownerId, Subject = 'Synthetic follow-up', ActivityDate = dueDate,
            Status = 'Not Started', Priority = 'Normal'
        );
        insert as user followUp;
        return followUp;
    }

    private static EscalateCaseAndRescheduleTask.Result requestPair(Case demo, Task followUp, Date dueDate) {
        EscalateCaseAndRescheduleTask.Request request = new EscalateCaseAndRescheduleTask.Request();
        request.caseNumber = demo.CaseNumber;
        request.taskId = followUp.Id;
        request.dueDate = String.valueOf(dueDate);
        return EscalateCaseAndRescheduleTask.run(new List<EscalateCaseAndRescheduleTask.Request>{ request })[0];
    }

    private static String escalatePair(Case demo, Task followUp, Date dueDate) {
        EscalateCaseAndRescheduleTask.Result result = requestPair(demo, followUp, dueDate);
        System.assertEquals('UPDATED', result.status, result.message);
        return result.runNumber;
    }

    private static User fixtureUser(String alias, Id profileId) {
        String address = alias + '.' + EncodingUtil.convertToHex(Crypto.generateAesKey(128)) + '@example.invalid';
        return new User(
            Alias = alias, Email = address, Username = address, ProfileId = profileId,
            LastName = 'Case Recovery Test', EmailEncodingKey = 'UTF-8', LanguageLocaleKey = 'en_US',
            LocaleSidKey = 'en_US', TimeZoneSidKey = 'America/Los_Angeles'
        );
    }

    private static User reviewer(String alias) {
        return [SELECT Id, Username FROM User WHERE Alias = :alias AND LastName = 'Case Recovery Test'
            WITH SYSTEM_MODE LIMIT 1];
    }

    private static Case freshCase() {
        return freshCase(UserInfo.getUserId());
    }

    private static Case freshCase(Id ownerId) {
        Case demo = new Case(OwnerId = ownerId, Subject = 'Synthetic priority recovery case',
            Status = 'New', Origin = 'Web', Priority = 'Low');
        insert as user demo;
        return [SELECT Id, CaseNumber FROM Case WHERE Id = :demo.Id WITH USER_MODE];
    }

    private static String escalate(Case demo) {
        EscalateCasePriority.Request request = new EscalateCasePriority.Request();
        request.caseNumber = demo.CaseNumber;
        EscalateCasePriority.Result result = EscalateCasePriority.escalate(
            new List<EscalateCasePriority.Request>{ request }
        )[0];
        System.assertEquals('UPDATED', result.status);
        return result.runNumber;
    }

    private static CasePriorityRecovery.Result prepare(String runNumber) {
        CasePriorityRecovery.Request request = new CasePriorityRecovery.Request();
        request.runNumber = runNumber;
        return CasePriorityRecovery.prepare(new List<CasePriorityRecovery.Request>{ request })[0];
    }

    private static void submit(String planNumber, User supervisor) {
        CasePriorityRecoveryView submitted = CasePriorityRecovery.submitRecovery(planNumber, supervisor.Username);
        System.assertEquals('SUBMITTED', submitted.status, submitted.message);
        System.assertNotEquals(null, submitted.submittedAt);
        System.assertEquals(false, submitted.canApprove);
    }

    private static CasePriorityRecoveryView approveAs(String planNumber, User supervisor) {
        CasePriorityRecoveryView result;
        System.runAs(supervisor) {
            result = CasePriorityRecovery.approveRecovery(planNumber);
        }
        return result;
    }

    private static void assertPriority(Id caseId, String priority, Decimal revision) {
        Case saved = [SELECT Priority, Priority_Revision__c FROM Case WHERE Id = :caseId WITH USER_MODE];
        System.assertEquals(priority, saved.Priority);
        System.assertEquals(revision, saved.Priority_Revision__c);
    }
}
