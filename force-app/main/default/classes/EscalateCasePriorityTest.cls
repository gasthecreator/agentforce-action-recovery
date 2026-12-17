@IsTest
private class EscalateCasePriorityTest {
    @TestSetup
    static void createOperators() {
        Id profileId = UserInfo.getProfileId();
        User operator = newTestUser('actyes', profileId);
        User userWithoutPermission = newTestUser('actno', profileId);
        PermissionSet escalation = [
            SELECT Id
            FROM PermissionSet
            WHERE Name = 'Case_Priority_Escalation'
            AND IsOwnedByProfile = false
            WITH SYSTEM_MODE
            LIMIT 1
        ];
        // Use a test user context so the fixture does not depend on spare org licenses.
        System.runAs(new User(Id = UserInfo.getUserId())) {
            insert as system new List<User>{ operator, userWithoutPermission };
            insert as system new PermissionSetAssignment(
                AssigneeId = operator.Id,
                PermissionSetId = escalation.Id
            );
        }
    }

    @IsTest
    static void savesExactChangeAndDoesNotJournalANoOp() {
        User operator = findUser('actyes');
        System.runAs(operator) {
            Case original = createCase('Low');
            List<EscalateCasePriority.Request> requests = new List<EscalateCasePriority.Request>{
                requestFor(original.CaseNumber)
            };

            Test.startTest();
            EscalateCasePriority.Result change = EscalateCasePriority.escalate(requests)[0];
            EscalateCasePriority.Result repeat = EscalateCasePriority.escalate(requests)[0];
            Test.stopTest();

            System.assertEquals('UPDATED', change.status);
            System.assertEquals(original.CaseNumber, change.caseNumber);
            System.assertEquals('Low', change.previousPriority);
            System.assertEquals('High', change.currentPriority);
            System.assertNotEquals(null, change.runNumber);
            System.assertEquals('ALREADY_HIGH', repeat.status);
            System.assertEquals(null, repeat.runNumber);
            Case currentCase = readCase(original.Id);
            System.assertEquals('High', currentCase.Priority);
            System.assertEquals(1, currentCase.Priority_Revision__c);

            List<Agent_Action_Change__c> entries = [
                SELECT Case__c, Case_Number__c, Field_API_Name__c, Before_Value__c, After_Value__c,
                       After_Revision__c, Action_Run__r.Name, Action_Run__r.Operation__c,
                       Action_Run__r.CreatedById
                FROM Agent_Action_Change__c
                WHERE Case__c = :original.Id
                WITH SYSTEM_MODE
            ];
            System.assertEquals(1, entries.size());
            Agent_Action_Change__c entry = entries[0];
            System.assertEquals(original.CaseNumber, entry.Case_Number__c);
            System.assertEquals('Priority', entry.Field_API_Name__c);
            System.assertEquals('Low', entry.Before_Value__c);
            System.assertEquals('High', entry.After_Value__c);
            System.assertEquals(currentCase.Priority_Revision__c, entry.After_Revision__c);
            System.assertEquals(change.runNumber, entry.Action_Run__r.Name);
            System.assertEquals('EscalateCasePriority/v1', entry.Action_Run__r.Operation__c);
            System.assertEquals(operator.Id, entry.Action_Run__r.CreatedById);
        }
    }

    @IsTest
    static void preservesResponseOrderAndSeparatesRunsForBatchedInputs() {
        System.runAs(findUser('actyes')) {
            Case firstCase = createCase('Low');
            Case secondCase = createCase('Medium');

            Test.startTest();
            List<EscalateCasePriority.Result> results = EscalateCasePriority.escalate(
                new List<EscalateCasePriority.Request>{
                    requestFor(''), requestFor(firstCase.CaseNumber),
                    requestFor(firstCase.CaseNumber), requestFor('does-not-exist'),
                    requestFor(secondCase.CaseNumber)
                }
            );
            Test.stopTest();

            System.assertEquals(5, results.size());
            System.assertEquals('CASE_NUMBER_REQUIRED', results[0].status);
            System.assertEquals('UPDATED', results[1].status);
            System.assertEquals('DUPLICATE_INPUT', results[2].status);
            System.assertEquals('CASE_UNAVAILABLE', results[3].status);
            System.assertEquals('UPDATED', results[4].status);
            System.assertEquals('Medium', results[4].previousPriority);
            System.assertNotEquals(results[1].runNumber, results[4].runNumber);
            System.assertEquals(2, [SELECT count() FROM Agent_Action_Run__c WITH SYSTEM_MODE]);
            System.assertEquals(2, [SELECT count() FROM Agent_Action_Change__c WITH SYSTEM_MODE]);
        }
    }

    @IsTest
    static void deniesCallerWithoutEscalationPermission() {
        System.runAs(findUser('actno')) {
            Case original = createCase('Low');

            Test.startTest();
            EscalateCasePriority.Result result = EscalateCasePriority.escalate(
                new List<EscalateCasePriority.Request>{ requestFor(original.CaseNumber) }
            )[0];
            Test.stopTest();

            System.assertEquals('NOT_AUTHORIZED', result.status);
            Case unchanged = [SELECT Priority FROM Case WHERE Id = :original.Id WITH USER_MODE];
            System.assertEquals('Low', unchanged.Priority);
            System.assertEquals(0, [SELECT count() FROM Agent_Action_Run__c WITH SYSTEM_MODE]);
            System.assertEquals(0, [SELECT count() FROM Agent_Action_Change__c WITH SYSTEM_MODE]);
        }
    }

    @IsTest
    static void revisionsTrackPriorityTransitionsAcrossOrdinaryEdits() {
        System.runAs(findUser('actyes')) {
            Case original = createCase('High');
            System.assertEquals(0, readCase(original.Id).Priority_Revision__c);

            update as user new Case(Id = original.Id, Subject = 'Corrected demo subject');
            System.assertEquals(0, readCase(original.Id).Priority_Revision__c);
            update as user new Case(Id = original.Id, Priority = 'Low');
            update as user new Case(Id = original.Id, Priority = 'High');

            Case currentCase = readCase(original.Id);
            System.assertEquals('High', currentCase.Priority);
            System.assertEquals(2, currentCase.Priority_Revision__c);
            System.assertEquals(0, [SELECT count() FROM Agent_Action_Run__c WITH SYSTEM_MODE]);
        }
    }

    private static User newTestUser(String alias, Id profileId) {
        String uniqueName = alias + '.' + EncodingUtil.convertToHex(Crypto.generateAesKey(128));
        return new User(
            Alias = alias,
            Email = uniqueName + '@example.invalid',
            EmailEncodingKey = 'UTF-8',
            LastName = 'Case Action Test',
            LanguageLocaleKey = 'en_US',
            LocaleSidKey = 'en_US',
            ProfileId = profileId,
            TimeZoneSidKey = 'America/Los_Angeles',
            Username = uniqueName + '@example.invalid'
        );
    }

    private static User findUser(String alias) {
        return [
            SELECT Id
            FROM User
            WHERE Alias = :alias AND LastName = 'Case Action Test'
            WITH SYSTEM_MODE
            LIMIT 1
        ];
    }

    private static Case createCase(String priority) {
        Case record = new Case(
            Subject = 'Synthetic escalation case', Origin = 'Web', Status = 'New', Priority = priority
        );
        insert as user record;
        return [SELECT Id, CaseNumber FROM Case WHERE Id = :record.Id WITH USER_MODE];
    }

    private static Case readCase(Id caseId) {
        return [
            SELECT Id, CaseNumber, Priority, Priority_Revision__c
            FROM Case
            WHERE Id = :caseId
            WITH USER_MODE
        ];
    }

    private static EscalateCasePriority.Request requestFor(String caseNumber) {
        EscalateCasePriority.Request request = new EscalateCasePriority.Request();
        request.caseNumber = caseNumber;
        return request;
    }
}
