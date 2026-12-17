public class CasePriorityRecoveryView {
    @AuraEnabled public String status { get; set; }
    @AuraEnabled public String message { get; set; }
    @AuraEnabled public Boolean canApprove { get; set; }
    @AuraEnabled public Boolean canSubmit { get; set; }
    @AuraEnabled public String planNumber { get; set; }
    @AuraEnabled public String runNumber { get; set; }
    @AuraEnabled public String caseNumber { get; set; }
    @AuraEnabled public String currentPriority { get; set; }
    @AuraEnabled public Decimal currentRevision { get; set; }
    @AuraEnabled public String proposedPriority { get; set; }
    @AuraEnabled public Decimal expectedRevision { get; set; }
    @AuraEnabled public Decimal restoredRevision { get; set; }
    @AuraEnabled public Id taskId { get; set; }
    @AuraEnabled public String taskSubject { get; set; }
    @AuraEnabled public Date currentTaskDueDate { get; set; }
    @AuraEnabled public Date proposedTaskDueDate { get; set; }
    @AuraEnabled public Decimal currentTaskRevision { get; set; }
    @AuraEnabled public Decimal expectedTaskRevision { get; set; }
    @AuraEnabled public Decimal restoredTaskRevision { get; set; }
    @AuraEnabled public Datetime expiresAt { get; set; }
    @AuraEnabled public String requestedBy { get; set; }
    @AuraEnabled public String assignedReviewer { get; set; }
    @AuraEnabled public Datetime submittedAt { get; set; }
    @AuraEnabled public String approvedBy { get; set; }
    @AuraEnabled public Datetime approvedAt { get; set; }
}
