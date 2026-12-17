@IsTest
private class CasePriorityRecoveryTest {
    @TestSetup
    static void createReviewers() {
        List<User> users = new List<User>{ fixtureUser('recvone'), fixtureUser('recvtwo') };
        Set<String> names = new Set<String>{
            'Case_Priority_Escalation', 'Case_Priority_Journal_Read', 'Case_Priority_Recovery'
        };
        List<PermissionSet> permissions = [
            SELECT Id FROM PermissionSet WHERE Name IN :names AND IsOwnedByProfile = false WITH SYSTEM_MODE
        ];
        System.assertEquals(3, permissions.size(), 'Install the three Case escalation and recovery permission sets.');
        System.runAs(new User(Id = UserInfo.getUserId())) {
            insert as system users;
            List<PermissionSetAssignment> grants = new List<PermissionSetAssignment>();
            for (User reviewer : users) {
                for (PermissionSet permission : permissions) {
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
            System.assertEquals(true, review.canApprove);
            System.assertEquals(run, review.runNumber);
            System.assertEquals('Low', review.proposedPriority);
            assertPriority(demo.Id, 'High', 1);
            CasePriorityRecoveryView approved = CasePriorityRecovery.approveRecovery(preview.planNumber);
            CasePriorityRecoveryView repeat = CasePriorityRecovery.approveRecovery(preview.planNumber);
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
            System.assertEquals(actor, receipt.Approved_By__c);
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

            update as user new Case(Id = demo.Id, Priority = 'Medium');
            update as user new Case(Id = demo.Id, Priority = 'High');
            Test.startTest();
            CasePriorityRecoveryView rejected = CasePriorityRecovery.approveRecovery(preview.planNumber);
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
            update as user new Case(Id = demo.Id, Subject = 'Updated while the recovery was in review');

            Test.startTest();
            CasePriorityRecoveryView approved = CasePriorityRecovery.approveRecovery(first);
            CasePriorityRecoveryView rejected = CasePriorityRecovery.approveRecovery(second);
            Test.stopTest();

            System.assertEquals('RESTORED', approved.status);
            System.assertEquals('STALE', rejected.status);
            assertPriority(demo.Id, 'Low', 2);
            Case selected = [SELECT Subject FROM Case WHERE Id = :demo.Id WITH USER_MODE];
            System.assertEquals('Updated while the recovery was in review', selected.Subject);
        }
    }

    @IsTest
    static void anotherReviewerCannotApproveAndTheOwnerCannotApproveAnExpiredPlan() {
        User first = reviewer('recvone');
        User second = reviewer('recvtwo');
        Id caseId;
        String planNumber;
        System.runAs(first) {
            Case demo = freshCase();
            caseId = demo.Id;
            planNumber = prepare(escalate(demo)).planNumber;
        }
        System.runAs(second) {
            CasePriorityRecoveryView blocked = CasePriorityRecovery.approveRecovery(planNumber);
            System.assertEquals('UNAVAILABLE', blocked.status);
            System.assertEquals(null, blocked.caseNumber);
        }
        System.runAs(first) {
            Recovery_Plan__c plan = [SELECT Id FROM Recovery_Plan__c WHERE Name = :planNumber WITH SYSTEM_MODE];
            Test.setCreatedDate(plan.Id, System.now().addMinutes(-16));
            Test.startTest();
            CasePriorityRecoveryView expired = CasePriorityRecovery.approveRecovery(planNumber);
            Test.stopTest();
            System.assertEquals('EXPIRED', expired.status);
            System.assertEquals(false, expired.canApprove);
            assertPriority(caseId, 'High', 1);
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

    private static User fixtureUser(String alias) {
        String address = alias + '.' + EncodingUtil.convertToHex(Crypto.generateAesKey(128)) + '@example.invalid';
        return new User(
            Alias = alias, Email = address, Username = address, ProfileId = UserInfo.getProfileId(),
            LastName = 'Case Recovery Test', EmailEncodingKey = 'UTF-8', LanguageLocaleKey = 'en_US',
            LocaleSidKey = 'en_US', TimeZoneSidKey = 'America/Los_Angeles'
        );
    }

    private static User reviewer(String alias) {
        return [SELECT Id FROM User WHERE Alias = :alias AND LastName = 'Case Recovery Test' WITH SYSTEM_MODE LIMIT 1];
    }

    private static Case freshCase() {
        Case demo = new Case(Subject = 'Synthetic priority recovery case', Status = 'New', Origin = 'Web', Priority = 'Low');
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

    private static void assertPriority(Id caseId, String priority, Decimal revision) {
        Case saved = [SELECT Priority, Priority_Revision__c FROM Case WHERE Id = :caseId WITH USER_MODE];
        System.assertEquals(priority, saved.Priority);
        System.assertEquals(revision, saved.Priority_Revision__c);
    }
}
