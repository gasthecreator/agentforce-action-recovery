trigger TaskRecoveryRevision on Task (before insert, before update) {
    for (Task record : Trigger.new) {
        record.Compound_Revision__c = Trigger.isInsert ? 0
            : (Trigger.oldMap.get(record.Id).Compound_Revision__c ?? 0) + 1;
    }
}
