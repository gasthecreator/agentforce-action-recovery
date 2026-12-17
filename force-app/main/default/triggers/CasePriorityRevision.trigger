trigger CasePriorityRevision on Case (before insert, before update) {
    for (Case record : Trigger.new) {
        if (Trigger.isInsert) {
            record.Priority_Revision__c = 0;
            record.Compound_Revision__c = 0;
        } else {
            Case previous = Trigger.oldMap.get(record.Id);
            record.Compound_Revision__c = (previous.Compound_Revision__c ?? 0) + 1;
            Decimal revision = previous.Priority_Revision__c ?? 0;
            if (record.Priority != previous.Priority) {
                revision++;
            }
            record.Priority_Revision__c = revision;
        }
    }
}
