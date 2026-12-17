# 60-second Agentforce Action Recovery demo

**0–12 seconds · Show Case and Task Escalation in Agentforce Builder**

> A support rep can ask Agentforce to raise a Case to High and move its follow-up Task's due date. After confirmation, Salesforce saves both edits and journals them under one run.

**12–28 seconds · Open plan `RP-0002` in Case Priority Recovery**

> One approval restored the Case to Low and the Task's due date to December 26. The receipt records the restored revision of each record.

**28–48 seconds · Open plans `RP-0004` and `RP-0003`**

> Here a newer Case edit set the priority to Medium. Recovery blocked both restores and kept the Task due December 29. In this run, only the Task was edited. Its December 31 due date and the Case's High priority both survived.

**48–60 seconds · Show the verified outcomes in the README**

> At approval, Apex locks both records and checks their revisions against the journal. If either revision changed, the plan goes stale before either record is written. All 13 Apex tests and seven simulated Agentforce checks passed.

The recorded plans are in the original Developer Edition org. To recreate them, use [fresh synthetic Cases and Tasks](../README.md#demo-a-case-and-follow-up-task).
