# aft-customizations-trigger

Adds automatic triggering to AFT customizations without changing the AFT framework.

AFT per-account pipelines (`<account_id>-customizations-pipeline`) use `DetectChanges = false`, so a push to the
customization repos does not start them. This module deploys, in the AFT management account, a CodePipeline that
starts on every push and invokes the native AFT Step Function `aft-invoke-customizations` in plan or apply mode.

## Requirements
- AFT **>= 1.22.0** (`PLAN_ONLY` pipeline variable and `plan_only` Step Function input).
  Per-account pipelines created before the upgrade must be regenerated once. This command does it without applying anything:
  ```bash
  aws stepfunctions start-execution \
    --state-machine-arn arn:aws:states:<REGION>:<AFT_MGMT_ACCOUNT_ID>:stateMachine:aft-invoke-customizations \
    --input '{"include":[{"type":"all"}],"plan_only":true}'
  ```
- AWS provider >= 6.0.
- Any AFT VCS provider using CodeConnections (GitHub, GitHub Enterprise Server, Bitbucket, GitLab.com, GitLab self-managed)
  or CodeCommit, detected from `/aft/config/vcs/provider`. With CodeCommit the pipeline is started by an EventBridge rule.
- The AFT management account is managed by AFT (account request) and this module is deployed through its account customization.

## Layout
```
aft-account-customizations/
└── aft-management/                  # account_customizations_name of the AFT management account
    └── terraform/
        ├── aft-providers.jinja      # existing
        ├── backend.jinja            # existing
        ├── aft_triggers.tf          # copy from "Usage" below
        └── modules/
            └── aft-customizations-trigger/
                ├── README.md
                ├── main.tf
                ├── variables.tf
                └── trigger.py
```

## Usage
`aft_triggers.tf` (outside the module folder). The provider is the one AFT renders from `aft-providers.jinja`.

```hcl
# Account customizations: targets = accounts whose customization folder changed in the push.
# One pipeline per account naming rule; with a single rule omit account_name_patterns (default "*").
module "aft_trigger_account_prod" {
  source = "./modules/aft-customizations-trigger"

  name                  = "aft-account-trigger-prod"
  type                  = "account"
  account_name_patterns = ["aws-*-prod"]
  stages = [
    { action = "plan" },
    { action = "approve" },
    { action = "apply" },
  ]
}

module "aft_trigger_account_test" {
  source = "./modules/aft-customizations-trigger"

  name                  = "aft-account-trigger-test"
  type                  = "account"
  account_name_patterns = ["aws-*-test"]
  stages                = [{ action = "apply" }]
}

# Global customizations: staged rollout by OU.
# module "aft_trigger_global" {
#   source = "./modules/aft-customizations-trigger"
#
#   name = "aft-global-customizations-trigger"
#   type = "global"
#   account_shared_paths = ["modules"] # optional: shared code in the account customizations repo
#   stages = [
#     { action = "apply", ous = ["Test (ou-ab12-11111111)"] },
#     { action = "plan", ous = ["Prod (ou-ab12-22222222)", "Infrastructure (ou-ab12-33333333)"] },
#     { action = "approve" },
#     { action = "apply", ous = ["Prod (ou-ab12-22222222)", "Infrastructure (ou-ab12-33333333)"] },
#   ]
# }
```

Other valid `stages`: plan only `[{ action = "plan" }]`, direct apply `[{ action = "apply" }]`.
OUs use the AFT format `Name (ou-id)`, which identifies an OU at any level of the tree. A plain name also works,
but if several OUs share it only the first one found is used.

## Inputs
| Name | Required | Description |
|---|---|---|
| `name` | yes | Pipeline name, also used for CodeBuild, IAM roles and log group |
| `type` | yes | `account` or `global` |
| `stages` | yes | Ordered list of `{ action = "plan" \| "approve" \| "apply", ous = [...] }`. `ous` only for `global`; empty = all AFT accounts |
| `account_name_patterns` | no | `account` only: glob patterns on the AFT account name, default `["*"]`. Only matching accounts are targeted |
| `account_shared_paths` | no | `global` only, not with CodeCommit: folders of the account customizations repo with shared code; a push under them also starts the pipeline |
| `revision_check` | no | `on` (default) or `off`, see "Latest commit and approvals" |
| `approval_sns_topic_arn` | no | SNS topic notified on manual approvals |

Repos, branches, CodeConnection, metadata table and plan bucket are read from the AFT SSM parameters `/aft/*`.

## How it works
- **Source**: both customization repos (AFT CodeConnection or CodeCommit). Any push on the repo matching `type` starts the
  pipeline; with `account_shared_paths`, the global pipeline also starts on pushes touching those folders of the account repo.
- **Resolve** (`account` only): `git diff` between the last successful automatic run and HEAD → changed top-level folders →
  accounts with the same `account_customizations_name` in `aft-request-metadata` whose name matches
  `account_name_patterns`. Following stages are skipped when there
  are no targets. The first run only records the baseline. Manual runs can set the `FOLDERS` variable (`auto` or `folder1,folder2`).
- **plan / apply**: starts `aft-invoke-customizations` with `plan_only`, `bypass_steps = ["provisioning_bootstrap"]` and
  the target accounts (`account`) or OUs (`global`), waits for the AFT pipelines, prints log links and, for plan, the
  resource changes read from `plan.json`. Accounts that did not run (busy pipeline or source download failure) are retried.
- **approve**: native CodePipeline manual approval.

## Failures and limitations
- **`NotStarted`**: AFT does not start an account pipeline that is already running (for example a run triggered by the
  other trigger pipeline or by hand).
- **`SourceFailed`**: the AFT pipeline failed while downloading its sources, before running anything. Typical cause:
  AFT sources use `CODE_ZIP`, which downloads repository archives through the Git provider API, and GitLab rate-limits
  archive downloads per user (the CodeConnection user). The trigger pipeline itself uses `git clone` and does not consume
  that limit. If it happens often, lower `maximum_concurrent_customizations` in the AFT module (e.g. 3 or 4).
- In both cases nothing was applied: the script waits for busy pipelines, pauses about a minute and re-invokes only
  those accounts, up to 3 retries; if they still fail the stage fails and can simply be retried.
- **Latest commit and approvals.** AFT always runs the latest commit of both repos, so a commit pushed after the plan
  could be applied under an older approval. Stages protecting an approval (plan before `approve`, apply after `approve`)
  therefore fail if commits relevant to their accounts arrived after the plan (global repo, the accounts' folders, shared
  folders): approve the newer execution or start the pipeline again. Other stages, or `revision_check = "off"`, only log a
  warning. Commits arriving while queued AFT pipelines start are reported afterwards as **`RevisionMismatch`**. The approval
  decides *when* to apply; *what* is applied is decided by the merge, so review changes in merge requests.
- **Global and account customizations always run together** for the targeted accounts: the AFT pipeline has both
  stages and the Step Function only selects accounts. The plan shows both.
- **Shared code in the account repo** (e.g. `modules/`) is not mapped to any account by the `account` pipeline: list it in
  `account_shared_paths` of the `global` pipeline, which rolls it out through its OU stages.
- **OUs**: AFT resolves `ous` to their direct child accounts only; list child OUs explicitly.
  Accounts in OUs not listed in any stage do not get global changes from this pipeline (only at their next AFT run): end
  with a stage `ous = []` (all accounts) if every account must be covered. Resolving nested OUs automatically would need
  read access to AWS Organizations from the AFT management account, which it does not have by default.
- **Account name patterns**: an account matching the patterns of two account pipelines is processed by both.
- **Scope**: one approval covers all accounts of an execution, there is no rollback if some accounts fail, and deleted
  customization folders are ignored (nothing is destroyed).

## Notes
- This module is deployed by the pipelines it triggers: if a change to it breaks the trigger, re-run the AFT management
  account customization manually with `aft-invoke-customizations`.
