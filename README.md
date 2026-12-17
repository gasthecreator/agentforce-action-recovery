# Agentforce Action Recovery

Agentforce Action Recovery is a Salesforce Developer Edition prototype for reversing an agent's Case escalation. An escalation can change the Case priority on its own or also reschedule its follow-up Task. Agentforce prepares one recovery plan from the original journal. A reviewer approves it in Lightning. For a combined action, Apex checks both records before restoring either one.

## Verified demo

Both scenarios ran on synthetic Cases in Agentforce Builder's **Live Test** and the Salesforce recovery screen. Salesforce records confirmed the final Case values, revisions, and plan states.

| Original run and review plan | What happened | Verified result |
| --- | --- | --- |
| `AR-0000` · `RP-0000` · Case `00001034` | The plan proposed High → Low at revision 1. A canceled approval left the Case at High, revision 1. With that same plan still open, separate Salesforce edits changed priority High → Medium → High. | Apex rejected the stale approval. The plan recorded **STALE**, and the Case stayed **High at revision 3**. |
| `AR-0001` · `RP-0001` · Case `00001035` | A separate escalation changed Low → High at revision 1. The reviewer opened an eligible plan and confirmed the restore. | Salesforce restored the Case to **Low at revision 2**. The plan recorded **RESTORED** with an approval receipt. |

Both original escalation journal rows remained intact. **All 13 Apex tests passed** in the Developer Edition, covering Case-only and compound escalations and recoveries, including intervening edits, replayed approvals, expired reviews, and plan ownership.

To show the recorded outcomes, open **Case Priority Recovery** from the App Launcher and look up `RP-0000` and `RP-0001`. Use fresh synthetic Cases to repeat the workflow from the beginning.

## Run the checks

The [Agent Script](agentforce/main/default/aiAuthoringBundles/Case_Escalation_Demo/Case_Escalation_Demo.agent) versions the escalation and recovery instructions, action inputs, and confirmation setting. Both checks require Python 3, a recent Salesforce CLI on `PATH`, and an authenticated developer org.

**Agent behavior.** Run this from the project root after authorizing an Agentforce-enabled developer org. The script uses Salesforce's simulated preview and checks the response and action trace for each prompt. It covers missing inputs, escalation confirmations, the exact run number passed into a preview, approval instructions, and an attempt to skip review. Simulated action results use mock data. [Salesforce preview modes](https://developer.salesforce.com/docs/ai/agentforce/guide/agent-dx-nga-preview.html)

```sh
python3 scripts/verify-agent.py --target-org recovery-dev
```

**Case-only records.** After completing both Case-only live demo paths, supply the corresponding plan and run numbers. The read-only checker compares each plan's state and reviewed snapshot with its supplied run's journal and current Case revision. Open the Lightning review page to inspect the approval receipt.

```sh
python3 scripts/verify-demo.py --target-org recovery-dev \
  --stale RP-0000:AR-0000 --restored RP-0001:AR-0001
```

The example numbers belong to the original synthetic demo. For a new run, use your plan and run numbers and check immediately after both scenarios, before changing the Cases again.

## How it works

```mermaid
flowchart LR
    A["Agentforce escalates a Case"] --> B["Apex saves the change and its journal"]
    B --> C["Agentforce prepares a recovery plan"]
    C --> D["Reviewer approves in Lightning"]
    D --> E{"Does the reviewed revision still match?"}
    E -->|Yes| F["Restore priority and save the receipt"]
    E -->|No| G["Block recovery and preserve the newer edit"]
```

- [Escalation action](force-app/main/default/classes/EscalateCasePriority.cls) writes the Case update and its journal in one transaction. The journal stores the before and after priorities, the revision, and the original run. An already-High Case produces no new journal entry.
- [Revision trigger](force-app/main/default/triggers/CasePriorityRevision.trigger) advances the revision on priority changes made by either Agentforce or a Salesforce user.
- [Recovery service](force-app/main/default/classes/CasePriorityRecovery.cls) saves a review plan and rechecks the journal and locked Case at approval time. It applies the restore and saves the receipt in the same transaction.

## Demo a Case and follow-up Task

Use the [60-second demo script](docs/demo-script.md) to walk through the three verified outcomes.

1. Deploy the Salesforce metadata and authorize your developer org as described below. The demo operator needs the three project permission sets and existing access to edit both the Case and its Task.
2. Create a synthetic **Low** priority Case and add an open, non-recurring Task with a due date. Open the Task record and copy its Salesforce record ID from the URL. Have the exact Case number and a different due date ready.
3. Open **Case Escalation Demo** in Agentforce Builder and select **Live Test**. From the project root, you can also run `sf agent preview --authoring-bundle Case_Escalation_Demo --use-live-actions --target-org recovery-dev --api-version 68.0`. Ask the agent to raise that Case to High and reschedule the specified Task ID to your new date in `YYYY-MM-DD` format. Confirm both edits together. The action returns one `AR-...` run with two changes, one for `Priority` and one for `ActivityDate`. [Agentforce Live Test](https://developer.salesforce.com/docs/ai/agentforce/guide/agent-dx-nga-preview.html)
4. Ask the agent to preview undoing that journal run. Open **Case Priority Recovery**, enter the `RP-...` number, and check both proposed values. Click **Approve and restore both** and confirm. The Case returns to Low and the Task returns to its original date under one approval receipt.
5. Use a fresh Case and Task for each conflict test. After creating a recovery plan, edit only the Case in one run and only the Task in another. When you approve either old plan, Salesforce records **STALE**. Both values stay as they were immediately before approval, and there is no restore receipt.

The compound action uses a [Case revision](force-app/main/default/triggers/CasePriorityRevision.trigger) and a [Task revision](force-app/main/default/triggers/TaskRecoveryRevision.trigger) that advance on every update. Approval locks the Case and Task, checks both journaled snapshots, and rolls back both writes if either restore or the receipt fails. A Task moved to a different Case or closed during review also blocks the plan. The Case-only workflow still checks its priority revision.

The following synthetic pairs ran through Agentforce Live Test and the Lightning approval screen. Salesforce records confirmed the final Case and Task values.

| Journal run and plan | Approval result | Final Case | Final Task due date |
| --- | --- | --- | --- |
| `AR-0002` · `RP-0002` | One approval restored both records | Low, revision 2 | 2026-12-26, revision 2 |
| `AR-0004` · `RP-0004` | A newer Case edit blocked both restores | Medium, revision 2 | 2026-12-29, revision 1 |
| `AR-0003` · `RP-0003` | A newer Task edit blocked both restores | High, revision 1 | 2026-12-31, revision 2 |

## 1. Set up the developer org

1. Follow [Trailhead's Employee Agent developer-org setup](https://trailhead.salesforce.com/content/learn/projects/quick-start-create-employee-agents-in-agentforce/enable-agentforce-and-review-default-topics-and-actions). Use that page's signup link for the special Developer Edition. Confirm the activation email and set your password in Salesforce. If you already have an Agentforce-enabled Developer Edition, you can use it.
2. Open **Setup → Salesforce Go → Agentforce Studio**. Follow the setup cards and turn on Agentforce Studio if needed. In the app launcher, open **Agentforce Studio → Agents → New Agent** and check that the **Agentforce Employee Agent** template is available. [Trailhead walkthrough](https://trailhead.salesforce.com/content/learn/projects/quick-start-create-employee-agents-in-agentforce/create-two-employee-agents)
3. Use Salesforce CLI to authorize this developer org. The login command opens Salesforce in a browser. If your developer org requires its own login domain, pass the org's My Domain URL with `--instance-url`. [Salesforce CLI installation](https://developer.salesforce.com/tools/salesforcecli) · [CLI browser login](https://developer.salesforce.com/docs/platform/salesforce-cli-reference/guide/cli_reference_org_login_web.html)

```sh
sf org login web --alias recovery-dev
```

## 2. Deploy and run the Apex tests

Run these commands from this project directory. Confirm the target alias is your developer org. The test data and permission changes made by the Apex test class are rolled back by Salesforce.

```sh
sf project deploy start --source-dir force-app --target-org recovery-dev --wait 10
sf apex run test --class-names EscalateCasePriorityTest CasePriorityRecoveryTest \
  --target-org recovery-dev --wait 10 --result-format human
sf org assign permset --name Case_Priority_Escalation --target-org recovery-dev
sf org assign permset --name Case_Priority_Journal_Read --target-org recovery-dev
sf org assign permset --name Case_Priority_Recovery --target-org recovery-dev
```

Deploy first so the action is available in Builder. The **Case Priority Escalation** permission set grants the action and access to read its revision field. The running user also needs existing access to edit the chosen Case and its Priority field. **Case Priority Journal Read** gives the demo operator read access to journal records available through sharing. Use the same developer-org user for the CLI and the first Agentforce Live Test. [Salesforce CLI deploy reference](https://developer.salesforce.com/docs/platform/salesforce-cli-reference/guide/cli_reference_project_deploy_start.html) · [Apex test reference](https://developer.salesforce.com/docs/platform/salesforce-cli-reference/guide/cli_reference_apex_run_test.html)

## 3. Create a test Case

For a fresh test, go to **Cases → New**. Set **Subject** to `Agentforce escalation demo`, **Status** to `New`, **Case Origin** to `Web`, and **Priority** to `Low`. Save and copy its exact **Case Number**, preserving leading zeros.

You can also seed the same fixture using the CLI in a standard Developer Edition.

```sh
sf data create record --sobject Case \
  --values "Subject='Agentforce escalation demo' Status=New Origin=Web Priority=Low" \
  --target-org recovery-dev
sf data query --target-org recovery-dev \
  --query "SELECT CaseNumber, Priority, Priority_Revision__c FROM Case WHERE Subject = 'Agentforce escalation demo' ORDER BY CreatedDate DESC LIMIT 1"
```

Before calling the action, confirm that the Case shows Low and revision 0.

## 4. Register the action in Agentforce

1. In **Agentforce Studio → Agents**, create an **Agentforce Employee Agent** named **Case Escalation Demo**. On this new demo agent, keep the escalation workflow separate from general CRM update actions. If the template added **General FAQ** and your org has no Data 360, remove that subagent as shown in the Trailhead walkthrough.
2. Create a subagent named **Case Escalation**. In Explorer, open the add menu beside the subagent and select **Create New Action**. Choose **Apex** and its invocable-method category if prompted. Select **Escalate Case Priority**. If you created it in the asset library, use **Add from Asset Library** inside your subagent. [Salesforce custom action walkthrough](https://help.salesforce.com/s/articleView?id=ai.agent_actions_custom.htm&language=en_US&type=5)
3. Enable **Require user confirmation**. Leave the Case number required. Include the outputs in agent context and turn on **Show in conversation** for **Result message**. Save.
4. In the subagent instructions, enter the following.

   > Handle requests to raise one Case to High priority. Ask for the exact Case number if it is missing. Use Escalate Case Priority for the requested Case. Wait for the action's confirmation. After the action finishes, report its actual status. If the action returns a run number, include it. Use the action output for any claim that the Case changed.

5. In **Preview**, choose **Live Test** and ask, `Set Case 00001234 to High priority.` Substitute your Case number. Decline the first confirmation and check that the Case remains Low. Ask again, approve, and inspect **Interaction Summary** to confirm that **Escalate Case Priority** ran. [Salesforce Builder testing](https://help.salesforce.com/s/articleView?id=ai.agent_test_in_builder.htm&language=en_US&type=5) · [Preview modes](https://help.salesforce.com/s/articleView?id=ai.agent_simulate_and_live_modes.htm&language=en_US&type=5)

## 5. Verify the Salesforce records

Replace `00001234` in both queries with the Case number.

```sh
sf data query --target-org recovery-dev \
  --query "SELECT CaseNumber, Priority, Priority_Revision__c FROM Case WHERE CaseNumber = '00001234'"
sf data query --target-org recovery-dev \
  --query "SELECT Action_Run__r.Name, Action_Run__r.Operation__c, Action_Run__r.CreatedById, Action_Run__r.CreatedDate, Case_Number__c, Field_API_Name__c, Before_Value__c, After_Value__c, After_Revision__c FROM Agent_Action_Change__c WHERE Case_Number__c = '00001234'"
```

The expected result after approval is **High** at revision **1**, with one journal row for **Priority**, **Low → High**, revision **1**, and the same run number the agent returned. After a declined prompt the journal query returns zero rows. After approving the same request again the Case stays High and the journal still has one row.

Run the journal query as the same user who ran the action and confirm they have **Case Priority Journal Read**. Apex writes the journal using the Case data it read and updated in user mode.

If the action says permission is missing, check **Setup → Permission Sets → Case Priority Escalation → Manage Assignments** for the Live Test user and verify that user can edit the Case in Salesforce. If Builder cannot find the action, check the source deployment, reopen the draft, and confirm the reference is the Apex invocable method. If your org uses different picklist values, verify that Case Priority includes the API value `High`. The fixture assumes the standard New, Web, Low, and Medium values.

The demo agent is saved as a draft in Agentforce Builder for Live Test.

## Preview and approve a priority recovery

Assign **Case Priority Recovery** to operators who may prepare and approve a recovery, alongside the journal access and Case permissions they need. Give the Employee Agent a **Case Priority Recovery** subagent with the **Preview Case Priority Recovery** Apex action. Keep the approval method on the Lightning review screen. In Live Test, ask `Preview undoing the Case priority change from journal run AR-0000.` For a fresh test, use the run number returned by your escalation.

Open **Case Priority Recovery** in the App Launcher, enter the returned `RP-...` plan number, and click **Open plan**. The page shows the Case, original run, current priority and revision, and proposed priority. The reviewer who created the plan can click **Approve and restore priority**, then confirm. A pending plan expires after 15 minutes. Approval rechecks the original journal and locks the Case before comparing the current priority and revision with the reviewed values. The Case update and approval receipt commit together.

To exercise the conflict check on a synthetic Case, leave an eligible plan open and change the Case's priority in a separate session. Change it back to the same value to verify that the newer priority revision still blocks the old plan. Approve the old plan and check that the page reports **Recovery blocked**. The Case retains the newer revision. An eligible recovery on a fresh synthetic Case restores the recorded previous priority and creates one approval receipt.

In the original demo org, the queries below reproduce the recorded evidence. For a fresh test, use your own Case, run, and plan numbers.

```sh
sf data query --target-org recovery-dev \
  --query "SELECT CaseNumber, Priority, Priority_Revision__c FROM Case WHERE CaseNumber IN ('00001034', '00001035')"
sf data query --target-org recovery-dev \
  --query "SELECT Action_Run__r.Name, Case_Number__c, Before_Value__c, After_Value__c, After_Revision__c FROM Agent_Action_Change__c WHERE Action_Run__r.Name IN ('AR-0000', 'AR-0001')"
sf data query --target-org recovery-dev \
  --query "SELECT Name, State__c, Expected_Revision__c FROM Recovery_Plan__c WHERE Name IN ('RP-0000', 'RP-0001')"
```
