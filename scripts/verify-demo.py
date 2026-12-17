"""Verify the two recovery outcomes by reading Salesforce records."""

import argparse
import json
import re
import subprocess
import sys


def demo_pair(value):
    match = re.fullmatch(r"(RP-[0-9]+):(AR-[0-9]+)", value)
    if not match:
        raise argparse.ArgumentTypeError("Use PLAN:RUN, for example RP-0000:AR-0000.")
    return match.groups()


def query_records(target_org, query):
    result = subprocess.run(
        ["sf", "data", "query", "--target-org", target_org, "--query", query, "--json"],
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode:
        try:
            error = json.loads(result.stdout).get("name", "CLI error")
        except ValueError:
            error = "CLI error"
        raise RuntimeError(f"Salesforce query failed ({error}). Check the alias and read access.")
    return json.loads(result.stdout)["result"]["records"]


def verify_plan(plan, journal, expected_state):
    case = journal.get("Case__r") or {}
    reviewed_revision = plan.get("Expected_Revision__c")
    current_revision = case.get("Priority_Revision__c")
    current_priority = case.get("Priority")
    checks = {
        f"plan state is {expected_state}": plan.get("State__c") == expected_state,
        "the journal identifies a Case priority escalation": (
            bool(case.get("CaseNumber"))
            and case.get("CaseNumber") == journal.get("Case_Number__c")
            and journal["Action_Run__r"].get("Operation__c") == "EscalateCasePriority/v1"
            and journal.get("Field_API_Name__c") == "Priority"
        ),
        "the plan matches the journal's original Low to High change": (
            journal.get("Before_Value__c") == plan.get("Proposed_Priority__c") == "Low"
            and journal.get("After_Value__c") == plan.get("Expected_Priority__c") == "High"
            and reviewed_revision is not None
            and journal.get("After_Revision__c") == reviewed_revision
        ),
    }
    if expected_state == "STALE":
        checks["a newer revision kept the Case at High after the round-trip edit"] = (
            reviewed_revision is not None
            and current_revision is not None
            and current_revision >= reviewed_revision + 2
            and current_priority == "High"
        )
    else:
        checks["the Case was restored to Low at the next revision"] = (
            reviewed_revision is not None
            and current_revision == reviewed_revision + 1
            and current_priority == "Low"
        )
    return [label for label, passed in checks.items() if not passed]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--target-org", required=True, help="Salesforce CLI alias of the demo org.")
    parser.add_argument("--stale", required=True, type=demo_pair, help="Blocked plan and its run.")
    parser.add_argument("--restored", required=True, type=demo_pair, help="Restored plan and its run.")
    args = parser.parse_args()
    stale_plan, stale_run = args.stale
    restored_plan, restored_run = args.restored
    if stale_plan == restored_plan or stale_run == restored_run:
        parser.error("Use a distinct plan and run for each outcome.")
    try:
        plan_rows = query_records(
            args.target_org,
            "SELECT Name, State__c, Expected_Priority__c, Proposed_Priority__c, "
            "Expected_Revision__c FROM Recovery_Plan__c "
            f"WHERE Name IN ('{stale_plan}', '{restored_plan}')",
        )
        journals = query_records(
            args.target_org,
            "SELECT Case_Number__c, Case__r.CaseNumber, Case__r.Priority, "
            "Case__r.Priority_Revision__c, Field_API_Name__c, Before_Value__c, "
            "After_Value__c, After_Revision__c, Action_Run__r.Name, Action_Run__r.Operation__c "
            "FROM Agent_Action_Change__c "
            f"WHERE Action_Run__r.Name IN ('{stale_run}', '{restored_run}')",
        )
    except (OSError, RuntimeError, ValueError, KeyError) as error:
        if isinstance(error, RuntimeError):
            print(error, file=sys.stderr)
        else:
            print("Could not read the Salesforce CLI response. Check that sf is on PATH.", file=sys.stderr)
        return 2

    plans = {row["Name"]: row for row in plan_rows}
    failed = False
    for (plan, run), state in ((args.stale, "STALE"), (args.restored, "RESTORED")):
        entries = [row for row in journals if row["Action_Run__r"]["Name"] == run]
        if plan not in plans or len(entries) != 1:
            failures = ["expected one visible plan and one journal row"]
        else:
            failures = verify_plan(plans[plan], entries[0], state)
        if failures:
            failed = True
            for failure in failures:
                print(f"FAIL {plan} / {run}: {failure}")
        else:
            print(f"PASS {plan} / {run}: {state}, Case revision, and original journal verified")
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())
