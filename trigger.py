"""Triggers AFT customizations from CodePipeline (runs in CodeBuild in the AFT management account).

MODE=resolve  changed folders -> accounts matching ACCOUNT_PATTERNS, exports HAS_TARGETS and TARGET_ACCOUNTS
MODE=plan     aft-invoke-customizations with plan_only=true, waits for the AFT pipelines and summarises the plans
MODE=apply    same as plan but applies; with STRICT=true stops if commits relevant to the targets arrived after the plan
"""
import fnmatch
import functools
import json
import os
import shlex
import subprocess
import sys
import time
import uuid

import boto3

E = os.environ
cp, sfn = boto3.client("codepipeline"), boto3.client("stepfunctions")
DONE = {"Succeeded", "Failed", "Stopped", "Superseded", "Cancelled"}
TAG = "aft-customizations-trigger"
COMMITS = {E.get("ACCOUNT_COMMIT"), E.get("GLOBAL_COMMIT")} - {None}
TARGETS = set(filter(None, E.get("TARGET_ACCOUNTS", "").split(",")))
STRICT = E.get("STRICT") == "true"  # stage protects an approval: newer relevant commits fail it, otherwise only warn


def log(msg):
    print(msg, flush=True)


def die(msg):
    log(f"ERROR: {msg}")
    sys.exit(1)


def executions(pipeline):
    for page in cp.get_paginator("list_pipeline_executions").paginate(pipelineName=pipeline):
        yield from page["pipelineExecutionSummaries"]


def revisions(summary, action=None):
    return {r["revisionId"] for r in summary.get("sourceRevisions", []) if action in (None, r["actionName"])}


def git(*args):
    r = subprocess.run(["git", *args], capture_output=True, text=True)
    return r.returncode, r.stdout


def top_folders(paths):
    return {p.split("/")[0] for p in paths.splitlines() if "/" in p and not p.startswith(".")}


@functools.lru_cache(maxsize=None)
def metadata():
    """(account id, account name, customization folder) of every AFT account."""
    pages = boto3.client("dynamodb").get_paginator("scan").paginate(
        TableName=E["META_TABLE"], ProjectionExpression="#i, #n, #c",
        ExpressionAttributeNames={"#i": "id", "#n": "account_name", "#c": "account_customizations_name"})
    return [(i["id"]["S"], i.get("account_name", {}).get("S", ""), i.get("account_customizations_name", {}).get("S"))
            for p in pages for i in p["Items"]]


@functools.lru_cache(maxsize=None)
def acceptable(rev):
    """True for the planned commits and for later account repo commits that cannot change what the targets get."""
    if rev in COMMITS:
        return True
    if git("cat-file", "-e", f"{rev}^{{commit}}")[0]:
        return False  # global repo commit, or unknown
    rc, out = git("diff", "--name-only", E["ACCOUNT_COMMIT"], rev)
    if rc:
        return False
    owners = {}
    for aid, _, folder in metadata():
        owners.setdefault(folder, set()).add(aid)
    # root files are ignored; shared folders (no owner) and, for global pipelines, any account folder are relevant
    return all(E["TYPE"] == "account" and f in owners and not owners[f] & TARGETS for f in top_folders(out))


# ---------------------------------------------------------------- resolve
def changed_folders():
    if E.get("FOLDERS", "auto") not in ("", "auto"):
        return {f.strip() for f in E["FOLDERS"].split(",") if f.strip()}
    base = next((x for x in executions(E["PIPELINE"]) if x["status"] == "Succeeded"
                 and x.get("trigger", {}).get("triggerType") != "StartPipelineExecution"), None)
    rev = next(iter(revisions(base, "account")), None) if base else None
    if not rev:
        log("No successful automatic run yet: this run becomes the baseline, no targets.")
        return set()
    if git("cat-file", "-e", f"{rev}^{{commit}}")[0]:
        git("fetch", "--quiet", "--unshallow")  # in case the clone is shallow
        if git("cat-file", "-e", f"{rev}^{{commit}}")[0]:
            die(f"base commit {rev} not found (force push?): re-run with the FOLDERS variable")
    rc, out = git("diff", "--name-only", rev, "HEAD")
    if rc:
        die("git diff failed")
    log(f"Diff {rev[:8]}..HEAD")
    return top_folders(out)


def resolve():
    folders = changed_folders()
    for f in sorted(f for f in folders if not os.path.isdir(f)):
        log(f"Skipping '{f}': folder not present in HEAD")
    folders = {f for f in folders if os.path.isdir(f)}
    patterns = json.loads(E.get("ACCOUNT_PATTERNS") or '["*"]')
    accounts, mapped = {}, set()
    for aid, name, folder in (metadata() if folders else []):
        if folder in folders:
            mapped.add(folder)
            if any(fnmatch.fnmatchcase(name, p) for p in patterns):
                accounts[aid] = folder
                log(f"{folder} -> {aid} ({name})")
            else:
                log(f"{folder} -> {aid} ({name}): outside account_name_patterns, skipped")
    for f in sorted(folders - mapped):
        log(f"WARNING: no AFT account has account_customizations_name = '{f}'")
    with open("/tmp/exports.env", "w") as fh:
        fh.write(f"export HAS_TARGETS={str(bool(accounts)).lower()}\n"
                 f"export TARGET_ACCOUNTS={shlex.quote(','.join(sorted(accounts)))}\n")


# ---------------------------------------------------------------- plan / apply
def identified_targets(arn):
    for page in sfn.get_paginator("get_execution_history").paginate(executionArn=arn):
        for ev in page["events"]:
            det = ev.get("stateExitedEventDetails", {})
            if det.get("name") == "Identify Targets":
                return json.loads(det["output"])["targets"]["pending_accounts"]
    die("targets not found in the aft-invoke-customizations history")


def aft_execution(account, t0, plan):
    """AFT pipeline execution started after t0 whose PLAN_ONLY matches the mode."""
    name = f"{account}-customizations-pipeline"
    summaries = cp.list_pipeline_executions(pipelineName=name, maxResults=20)["pipelineExecutionSummaries"]
    for x in sorted((s for s in summaries if s["startTime"] >= t0), key=lambda s: s["startTime"]):
        pe = cp.get_pipeline_execution(pipelineName=name, pipelineExecutionId=x["pipelineExecutionId"])
        variables = {v["name"]: v.get("resolvedValue") for v in pe["pipelineExecution"].get("variables", [])}
        if variables.get("PLAN_ONLY", "false") == str(plan).lower():
            return pe["pipelineExecution"]
    return None


def wait_pipelines(targets, t0, plan):
    found, result, grace = {}, {}, time.time() + 180
    while len(result) < len(targets):
        for a in (a for a in targets if a not in result):
            pe = (cp.get_pipeline_execution(pipelineName=f"{a}-customizations-pipeline",
                                            pipelineExecutionId=found[a])["pipelineExecution"]
                  if a in found else aft_execution(a, t0, plan))
            if pe is None:
                if time.time() > grace:  # AFT skips accounts whose pipeline is already running
                    result[a] = "NotStarted"
                    log(f"{a}: NotStarted (pipeline already running, skipped by AFT)")
                continue
            found[a] = pe["pipelineExecutionId"]
            if pe["status"] in DONE:
                used = {r["revisionId"] for r in pe.get("artifactRevisions", [])}
                if pe["status"] == "Failed" and source_failed(a, pe["pipelineExecutionId"]):
                    result[a] = "SourceFailed"
                else:
                    mismatch = pe["status"] == "Succeeded" and not all(acceptable(r) for r in used)
                    result[a] = "RevisionMismatch" if mismatch else pe["status"]
                log(f"{a}: {result[a]}")
        if len(result) < len(targets):
            time.sleep(30)
    return found, result


def source_failed(account, execution_id):
    """Source download failed (e.g. GitLab archive rate limit): nothing ran, safe to retry."""
    details = cp.list_action_executions(pipelineName=f"{account}-customizations-pipeline",
                                        filter={"pipelineExecutionId": execution_id})["actionExecutionDetails"]
    return any(d["stageName"] == "Source" and d["status"] == "Failed" for d in details)


def wait_idle(accounts):
    def running(a):
        x = cp.list_pipeline_executions(pipelineName=f"{a}-customizations-pipeline", maxResults=1)
        return any(s["status"] == "InProgress" for s in x["pipelineExecutionSummaries"])
    while any(running(a) for a in accounts):
        time.sleep(30)


def report(found, t0, plan):
    s3 = boto3.client("s3")
    for a, eid in sorted(found.items()):
        log(f"\n=== {a}")
        details = cp.list_action_executions(pipelineName=f"{a}-customizations-pipeline",
                                            filter={"pipelineExecutionId": eid})["actionExecutionDetails"]
        for d in details:
            url = d.get("output", {}).get("executionResult", {}).get("externalExecutionUrl")
            if url and d["stageName"] != "Source":
                log(f"  log {d['stageName']}: {url}")
        if not plan:
            continue
        objs = [o for p in s3.get_paginator("list_objects_v2").paginate(Bucket=E["PLAN_BUCKET"], Prefix=f"{a}/")
                for o in p.get("Contents", []) if o["LastModified"] >= t0]
        for o in sorted(objs, key=lambda o: o["Key"]):
            doc = json.load(s3.get_object(Bucket=E["PLAN_BUCKET"], Key=o["Key"])["Body"])
            changes = [f"{'/'.join(r['change']['actions'])} {r['address']}" for r in doc.get("resource_changes", [])
                       if r["change"]["actions"] not in (["no-op"], ["read"])]
            log(f"  {o['Key'].split('/')[-2]}: {len(changes)} changes")
            for c in changes:
                log(f"    {c}")


def trigger_pipelines():
    pages = boto3.client("resourcegroupstaggingapi").get_paginator("get_resources").paginate(TagFilters=[{"Key": TAG}])
    arns = [r["ResourceARN"] for p in pages for r in p["ResourceTagMappingList"]]
    return {a.split(":")[-1] for a in arns if ":codepipeline:" in a} | {E["PIPELINE"]}


def check_not_superseded():
    """Apply guard: no trigger pipeline started after this plan with commits relevant to these targets."""
    start = next(x["startTime"] for x in executions(E["PIPELINE"]) if x["pipelineExecutionId"] == E["EXEC_ID"])
    for name in sorted(trigger_pipelines()):
        for x in executions(name):
            if x["startTime"] <= start:
                break
            if not all(acceptable(r) for r in revisions(x)):
                die(f"commits relevant to these accounts arrived after the plan ({name}, execution "
                    f"{x['pipelineExecutionId']}): approve a newer execution of this pipeline or start it again")


def invoke(include, plan):
    ex = sfn.start_execution(
        stateMachineArn=E["SFN_ARN"], name=f"{E['PIPELINE'][:50]}-{uuid.uuid4().hex[:12]}",
        input=json.dumps({"include": include, "plan_only": plan, "bypass_steps": ["provisioning_bootstrap"]}))
    log(f"aft-invoke-customizations ({'plan' if plan else 'apply'}): {ex['executionArn']}")
    while (d := sfn.describe_execution(executionArn=ex["executionArn"]))["status"] == "RUNNING":
        time.sleep(20)
    if d["status"] != "SUCCEEDED":
        die(f"aft-invoke-customizations ended with status {d['status']}")
    targets = identified_targets(ex["executionArn"])
    log(f"Accounts identified by AFT: {len(targets)}")
    return ex["startDate"], targets


def run(plan, attempts=4):
    if E["TYPE"] == "account":
        if not TARGETS:
            return log("No target accounts.")
        include = [{"type": "accounts", "target_value": sorted(TARGETS)}]
    else:
        ous = json.loads(E.get("OUS") or "[]")
        include = [{"type": "ous", "target_value": ous} if ous else {"type": "all"}]

    found, result, start = {}, {}, None
    for attempt in range(1, attempts + 1):
        if not plan and STRICT:
            check_not_superseded()
        t0, targets = invoke(include, plan)
        start = start or t0
        f, r = wait_pipelines(targets, t0, plan)
        found.update(f)
        result.update(r)
        retry = sorted(a for a, s in r.items() if s in ("NotStarted", "SourceFailed"))
        if not retry or attempt == attempts:
            break
        log(f"Retry {attempt}/{attempts - 1}: {len(retry)} accounts did not run (busy pipeline or source download failure)")
        wait_idle(retry)
        time.sleep(60)  # let per-minute source download limits (e.g. GitLab archives) reset
        include = [{"type": "accounts", "target_value": retry}]

    report(found, start, plan)
    if not STRICT and "RevisionMismatch" in result.values():
        log("WARNING: some accounts ran newer commits than this execution (no approval to protect, not a failure)")
    failed = {a: s for a, s in result.items() if s != "Succeeded" and (STRICT or s != "RevisionMismatch")}
    if failed:
        die(f"{len(failed)}/{len(result)} accounts failed: {json.dumps(failed, indent=1)}")
    log(f"\nOK: {len(result)} accounts")


if __name__ == "__main__":
    resolve() if E["MODE"] == "resolve" else run(E["MODE"] == "plan")
