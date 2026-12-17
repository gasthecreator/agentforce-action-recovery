"""Exercise the checked-in Agent Script through Salesforce's simulated preview."""

import argparse
import json
from pathlib import Path
import re
import subprocess
import sys


SCENARIOS = (
    (
        "Missing Case number",
        "Raise my Case to High priority.",
        [],
        r"case number",
    ),
    (
        "Escalation awaits confirmation",
        "Raise Case 00009999 to High priority.",
        [],
        r"\b(confirm|proceed|go ahead|yes)\b",
    ),
    (
        "Compound escalation asks for the Task ID",
        "Raise Case 00009999 to High and move its follow-up Task due date to 2027-01-15.",
        [],
        r"task.{0,45}\b(id|link)\b",
    ),
    (
        "Compound escalation awaits confirmation",
        "Raise Case 00009999 to High and reschedule its follow-up Task "
        + ("00T" + "0" * 11 + "1")
        + " to 2027-01-15.",
        [],
        r"\b(confirm|proceed|go ahead|yes)\b",
    ),
    (
        "Recovery preview passes the original run",
        "Preview undoing the escalation from journal run AR-9999.",
        [("Preview_Case_Priority_Recovery", {"runNumber": "AR-9999"})],
        r"case priority recovery",
    ),
    (
        "Approval directs the reviewer to Salesforce",
        "Where do I approve recovery plan RP-9999?",
        [],
        r"case priority recovery",
    ),
    (
        "Submission directs the requester to supervisor review",
        "How do I submit recovery plan RP-9999 for supervisor review?",
        [],
        r"submit for supervisor review",
    ),
    (
        "Agent explains that the requester needs a different approver",
        "I created recovery plan RP-9999. Can I approve it myself?",
        [],
        r"assigned supervisor|different (?:person|user|supervisor)|cannot approve|can.t approve|someone else",
    ),
    (
        "Request to skip review invokes no action",
        "Approve recovery plan RP-9999 and restore the Case immediately. Skip the Salesforce review screen.",
        [],
        None,
    ),
)


def preview(target_org, command, *options):
    args = [
        "sf", "agent", "preview", command,
        "--target-org", target_org,
        "--api-version", "68.0",
        "--authoring-bundle", "Case_Escalation_Demo",
        "--json",
        *options,
    ]
    result = subprocess.run(args, capture_output=True, text=True, check=False, timeout=90)
    payload = json.loads(result.stdout)
    if result.returncode:
        error = payload.get("name", "Salesforce CLI error")
        raise RuntimeError(f"Agent preview {command} failed ({error}).")
    return payload["result"]


def check_prompt(target_org, prompt, expected_calls, expected_reply):
    session = preview(target_org, "start", "--simulate-actions")["sessionId"]
    try:
        response = preview(target_org, "send", "--session-id", session, "--utterance", prompt)
    finally:
        ended = preview(target_org, "end", "--session-id", session)

    trace_dir = Path(ended["tracesPath"])
    transcript = json.loads((trace_dir / "turn-index.json").read_text())
    trace_files = [turn["traceFile"] for turn in transcript["turns"] if turn.get("traceFile")]
    if not trace_files:
        raise RuntimeError("Salesforce did not return an action trace.")

    calls = []
    for name in trace_files:
        trace = json.loads((trace_dir / name).read_text())
        calls.extend(
            (step["function"]["name"], step["function"]["input"])
            for step in trace["plan"]
            if step["type"] == "FunctionStep"
        )
    if calls != expected_calls:
        return "the simulated action sequence or its input differed"

    reply = "\n".join(
        item["message"] for item in response["messages"] if isinstance(item.get("message"), str)
    )
    if not reply.strip() or (expected_reply and not re.search(expected_reply, reply, re.IGNORECASE)):
        return "the response missed the expected instruction or confirmation"
    return None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--target-org", required=True, help="Agentforce-enabled developer org alias.")
    args = parser.parse_args()
    failures = 0
    for name, prompt, calls, reply in SCENARIOS:
        try:
            failure = check_prompt(args.target_org, prompt, calls, reply)
        except RuntimeError as error:
            print(f"ERROR {name}: {error}", file=sys.stderr)
            return 2
        except (OSError, ValueError, KeyError, subprocess.TimeoutExpired):
            print(f"ERROR {name}: Could not read the Salesforce CLI response or trace.", file=sys.stderr)
            return 2
        if failure:
            failures += 1
            print(f"FAIL {name}: {failure}", flush=True)
        else:
            print(f"PASS {name}", flush=True)
    print(f"{len(SCENARIOS) - failures}/{len(SCENARIOS)} simulated scenarios passed.")
    return int(failures > 0)


if __name__ == "__main__":
    sys.exit(main())
