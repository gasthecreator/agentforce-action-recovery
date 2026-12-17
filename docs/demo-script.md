# 60-second Agentforce Action Recovery demo

**0–15 seconds · Show the Agentforce preview and requester handoff**

> Agentforce raises the Case priority and reschedules its follow-up Task under one journal run. The requester previews the undo and submits it to a different supervisor. Salesforce blocked self-approval on both test plans.

**15–32 seconds · Open the receipt for `RP-0005`**

> The supervisor opened the same plan and approved it once. The Case returned to Low and the Task returned to its December 27 due date. One receipt names the approver and records both restored revisions.

**32–50 seconds · Open the blocked plan `RP-0006`**

> Here the Task due date moved after submission. When the supervisor tried to approve, Salesforce blocked both restores. The Task kept its newer January 1 date, and the Case stayed High.

**50–60 seconds · Show the verified outcomes in the README**

> At approval, Apex locks both records and rechecks their revisions before either write. Fourteen Apex tests and nine Agentforce simulations passed.

To recreate the live handoff, use [two Salesforce users with the demo permissions](../README.md#preview-and-approve-a-recovery) and [fresh synthetic Cases and Tasks](../README.md#demo-a-case-and-follow-up-task).
