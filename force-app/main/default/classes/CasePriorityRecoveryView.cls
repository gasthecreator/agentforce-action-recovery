public class CasePriorityRecoveryView {
    @AuraEnabled public String status { get; set; }
    @AuraEnabled public String message { get; set; }
    @AuraEnabled public Boolean canApprove { get; set; }
    @AuraEnabled public String planNumber { get; set; }
    @AuraEnabled public String runNumber { get; set; }
    @AuraEnabled public String caseNumber { get; set; }
    @AuraEnabled public String currentPriority { get; set; }
    @AuraEnabled public Decimal currentRevision { get; set; }
    @AuraEnabled public String proposedPriority { get; set; }
    @AuraEnabled public Decimal expectedRevision { get; set; }
    @AuraEnabled public Decimal restoredRevision { get; set; }
    @AuraEnabled public Datetime expiresAt { get; set; }
    @AuraEnabled public Datetime approvedAt { get; set; }
}
