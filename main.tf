terraform {
  required_version = ">= 1.6.1"
  required_providers {
    aws = { source = "hashicorp/aws", version = ">= 6.0.0, < 7.0.0" }
  }
}

# ------------------------------------------------------------------ configuration read from AFT (no duplicated inputs)
data "aws_partition" "this" {}
data "aws_region" "this" {}
data "aws_caller_identity" "this" {}
data "aws_kms_alias" "aft" { name = "alias/aft" }
data "aws_sfn_state_machine" "invoke" { name = "aft-invoke-customizations" }

data "aws_ssm_parameter" "aft" {
  for_each = toset([
    "config/vcs/provider",
    "config/vcs/codeconnections-connection-arn",
    "config/account-customizations/repo-name",
    "config/account-customizations/repo-branch",
    "config/global-customizations/repo-name",
    "config/global-customizations/repo-branch",
    "resources/ddb/aft-request-metadata-table-name",
    "resources/s3/aft-plan-output-bucket-name",
  ])
  name = "/aft/${each.key}"
}

locals {
  ssm        = { for k, v in data.aws_ssm_parameter.aft : k => v.insecure_value }
  connection = local.ssm["config/vcs/codeconnections-connection-arn"]
  codecommit = local.ssm["config/vcs/provider"] == "codecommit" # otherwise a CodeConnections provider
  repos = { for r in ["account", "global"] : r => {
    name   = local.ssm["config/${r}-customizations/repo-name"]
    branch = local.ssm["config/${r}-customizations/repo-branch"]
  } }
  account_only = var.type == "account" ? [1] : []
  repo_arn     = { for k, v in local.repos : k => format(local.arn, "codecommit", v.name) }
  arn          = "arn:${data.aws_partition.this.partition}:%s:${data.aws_region.this.region}:${data.aws_caller_identity.this.account_id}:%s"
  plan_bucket  = "arn:${data.aws_partition.this.partition}:s3:::${local.ssm["resources/s3/aft-plan-output-bucket-name"]}"

  stages = [for i, s in var.stages : {
    name   = substr(join("-", compact([format("%02d", i + 1), s.action, replace(join("-", s.ous), "/[^A-Za-z0-9._-]/", "")])), 0, 100)
    action = s.action
    env = jsonencode([for k, v in merge({
      MODE           = s.action
      OUS            = jsonencode(s.ous)
      EXEC_ID        = "#{codepipeline.PipelineExecutionId}"
      ACCOUNT_COMMIT = "#{account.CommitId}"
      GLOBAL_COMMIT  = "#{global.CommitId}"
      # STRICT (revision_check = "on"): the stage protects an approval, i.e. an approve between this plan
      # and the next apply, or between the previous apply and this apply
      STRICT = tostring(var.revision_check == "on" && anytrue([for j, o in var.stages : o.action == "approve" && (s.action == "plan"
        ? j > i && j < min(concat([for k, x in var.stages : k if k > i && x.action == "apply"], [length(var.stages)])...)
        : j < i && j > max(concat([for k, x in var.stages : k if k < i && x.action == "apply"], [-1])...)
      )]))
    }, var.type == "account" ? { TARGET_ACCOUNTS = "#{resolve.TARGET_ACCOUNTS}" } : {}) : { name = k, value = v, type = "PLAINTEXT" }])
  }]

  approval = { for k, v in {
    CustomData      = "Review the plan summary and log links in the previous stage."
    NotificationArn = var.approval_sns_topic_arn
  } : k => v if v != null }

  buildspec = yamlencode({
    version = "0.2"
    env = {
      "git-credential-helper" = "yes"
      variables               = { HAS_TARGETS = "false", TARGET_ACCOUNTS = "" }
      "exported-variables"    = ["HAS_TARGETS", "TARGET_ACCOUNTS"]
    }
    phases = {
      build = { commands = [
        "echo '${filebase64("${path.module}/trigger.py")}' | base64 -d > /tmp/trigger.py",
        "python3 /tmp/trigger.py",
        "if [ -f /tmp/exports.env ]; then . /tmp/exports.env; fi",
      ] }
    }
  })
}

# ------------------------------------------------------------------ pipeline
resource "aws_codepipeline" "this" {
  name           = var.name
  pipeline_type  = "V2"
  execution_mode = "SUPERSEDED"
  tags           = { "aft-customizations-trigger" = var.type } # lets the apply guard find all trigger pipelines
  role_arn       = aws_iam_role.this["codepipeline"].arn

  artifact_store {
    location = aws_s3_bucket.artifacts.bucket
    type     = "S3"
  }

  dynamic "variable" {
    for_each = local.account_only
    content {
      name          = "FOLDERS"
      default_value = "auto"
      description   = "auto = folders changed since the last successful automatic run; otherwise a comma-separated list of folders"
    }
  }

  # CodeConnections: any push on the repo matching type starts the pipeline (CodeCommit: EventBridge rule below).
  dynamic "trigger" {
    for_each = local.codecommit ? [] : [1]
    content {
      provider_type = "CodeStarSourceConnection"
      git_configuration {
        source_action_name = var.type
        push {
          branches { includes = [local.repos[var.type].branch] }
        }
      }
    }
  }

  # type = global: pushes touching shared code in the account customizations repo also start it.
  dynamic "trigger" {
    for_each = length(var.account_shared_paths) > 0 && !local.codecommit ? [1] : []
    content {
      provider_type = "CodeStarSourceConnection"
      git_configuration {
        source_action_name = "account"
        push {
          branches { includes = [local.repos.account.branch] }
          file_paths { includes = [for p in var.account_shared_paths : "${trim(p, "/")}/**"] }
        }
      }
    }
  }

  stage {
    name = "Source"
    dynamic "action" {
      for_each = local.repos
      content {
        name             = action.key
        namespace        = action.key
        category         = "Source"
        owner            = "AWS"
        provider         = local.codecommit ? "CodeCommit" : "CodeStarSourceConnection"
        version          = "1"
        output_artifacts = ["${action.key}_src"] # must differ from the namespace
        configuration = merge(
          local.codecommit
          ? tomap({ RepositoryName = action.value.name, PollForSourceChanges = "false" })
          : tomap({ ConnectionArn = local.connection, FullRepositoryId = action.value.name, DetectChanges = "false" }),
          {
            BranchName           = action.value.branch
            OutputArtifactFormat = "CODEBUILD_CLONE_REF" # git clone in CodeBuild: no GitLab archive API calls
        })
      }
    }
  }

  dynamic "stage" {
    for_each = local.account_only
    content {
      name = "Resolve"
      action {
        name            = "ChangedFolders"
        namespace       = "resolve"
        category        = "Build"
        owner           = "AWS"
        provider        = "CodeBuild"
        version         = "1"
        input_artifacts = ["account_src"]
        configuration = {
          ProjectName = aws_codebuild_project.this.name
          EnvironmentVariables = jsonencode([
            { name = "MODE", value = "resolve", type = "PLAINTEXT" },
            { name = "FOLDERS", value = "#{variables.FOLDERS}", type = "PLAINTEXT" },
          ])
        }
      }
    }
  }

  dynamic "stage" {
    for_each = local.stages
    content {
      name = stage.value.name

      # type = account: skip the stage when no changed folder maps to an AFT account
      dynamic "before_entry" {
        for_each = local.account_only
        content {
          condition {
            result = "SKIP"
            rule {
              name = "HasTargets"
              rule_type_id {
                category = "Rule"
                owner    = "AWS"
                provider = "VariableCheck"
                version  = "1"
              }
              configuration = { Variable = "#{resolve.HAS_TARGETS}", Operator = "EQ", Value = "true" }
            }
          }
        }
      }

      action {
        name            = stage.value.action == "approve" ? "Approve" : "Run"
        category        = stage.value.action == "approve" ? "Approval" : "Build"
        owner           = "AWS"
        provider        = stage.value.action == "approve" ? "Manual" : "CodeBuild"
        version         = "1"
        input_artifacts = stage.value.action == "approve" ? [] : ["account_src"]
        configuration = stage.value.action == "approve" ? tomap(local.approval) : tomap({
          ProjectName          = aws_codebuild_project.this.name
          EnvironmentVariables = stage.value.env
        })
      }
    }
  }

  lifecycle {
    precondition {
      condition     = var.type == "global" || alltrue([for s in var.stages : length(s.ous) == 0])
      error_message = "stages[*].ous is only allowed with type = \"global\"."
    }
    precondition {
      condition     = var.type == "global" || length(var.account_shared_paths) == 0
      error_message = "account_shared_paths is only allowed with type = \"global\"."
    }
    precondition {
      condition     = var.type == "account" || join(",", var.account_name_patterns) == "*"
      error_message = "account_name_patterns is only allowed with type = \"account\"."
    }
    precondition {
      condition     = !local.codecommit || length(var.account_shared_paths) == 0
      error_message = "account_shared_paths is not supported with CodeCommit (no file path filters)."
    }
  }
}

# ------------------------------------------------------------------ CodeCommit trigger (EventBridge)
resource "aws_cloudwatch_event_rule" "codecommit" {
  count = local.codecommit ? 1 : 0
  name  = var.name
  event_pattern = jsonencode({
    source        = ["aws.codecommit"]
    "detail-type" = ["CodeCommit Repository State Change"]
    resources     = [local.repo_arn[var.type]]
    detail = {
      event         = ["referenceCreated", "referenceUpdated"]
      referenceType = ["branch"]
      referenceName = [local.repos[var.type].branch]
    }
  })
}

resource "aws_cloudwatch_event_target" "codecommit" {
  count    = local.codecommit ? 1 : 0
  rule     = aws_cloudwatch_event_rule.codecommit[0].name
  arn      = aws_codepipeline.this.arn
  role_arn = aws_iam_role.this["events"].arn
}

# ------------------------------------------------------------------ CodeBuild (single project, behaviour selected by MODE)
resource "aws_cloudwatch_log_group" "this" {
  name              = "/aws/codebuild/${var.name}"
  retention_in_days = 90
}

resource "aws_codebuild_project" "this" {
  name          = var.name
  service_role  = aws_iam_role.this["codebuild"].arn
  build_timeout = 480

  artifacts { type = "CODEPIPELINE" }

  source {
    type      = "CODEPIPELINE"
    buildspec = local.buildspec
  }

  environment {
    compute_type = "BUILD_GENERAL1_SMALL"
    image        = "aws/codebuild/amazonlinux-x86_64-standard:6.0"
    type         = "LINUX_CONTAINER"
    dynamic "environment_variable" {
      for_each = {
        TYPE             = var.type
        ACCOUNT_PATTERNS = jsonencode(var.account_name_patterns)
        PIPELINE    = var.name
        SFN_ARN     = data.aws_sfn_state_machine.invoke.arn
        META_TABLE  = local.ssm["resources/ddb/aft-request-metadata-table-name"]
        PLAN_BUCKET = local.ssm["resources/s3/aft-plan-output-bucket-name"]
      }
      content {
        name  = environment_variable.key
        value = environment_variable.value
      }
    }
  }

  logs_config {
    cloudwatch_logs { group_name = aws_cloudwatch_log_group.this.name }
  }
}

# ------------------------------------------------------------------ artifact bucket
resource "aws_s3_bucket" "artifacts" {
  bucket_prefix = "aft-ext-artifacts-"
  force_destroy = true
}

resource "aws_s3_bucket_public_access_block" "artifacts" {
  bucket                  = aws_s3_bucket.artifacts.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_lifecycle_configuration" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id
  rule {
    id     = "expire"
    status = "Enabled"
    filter {}
    expiration { days = 30 }
  }
}

resource "aws_s3_bucket_policy" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenyInsecureTransport"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [aws_s3_bucket.artifacts.arn, "${aws_s3_bucket.artifacts.arn}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })
}

# ------------------------------------------------------------------ IAM (least privilege)
data "aws_iam_policy_document" "trust" {
  for_each = toset(concat(["codepipeline", "codebuild"], local.codecommit ? ["events"] : []))
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["${each.key}.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.this.account_id]
    }
  }
}

resource "aws_iam_role" "this" {
  for_each           = data.aws_iam_policy_document.trust
  name               = "${var.name}-${each.key}"
  assume_role_policy = each.value.json
}

data "aws_iam_policy_document" "codepipeline" {
  statement {
    actions   = ["s3:GetObject", "s3:GetObjectVersion", "s3:PutObject", "s3:GetBucketVersioning"]
    resources = [aws_s3_bucket.artifacts.arn, "${aws_s3_bucket.artifacts.arn}/*"]
  }
  dynamic "statement" {
    for_each = local.codecommit ? [] : [1]
    content {
      actions   = ["codeconnections:UseConnection", "codestar-connections:UseConnection"]
      resources = [local.connection]
    }
  }
  dynamic "statement" {
    for_each = local.codecommit ? [1] : []
    content {
      actions = ["codecommit:GetBranch", "codecommit:GetCommit", "codecommit:GetRepository", "codecommit:UploadArchive",
      "codecommit:GetUploadArchiveStatus", "codecommit:CancelUploadArchive"]
      resources = values(local.repo_arn)
    }
  }
  statement {
    actions   = ["codebuild:StartBuild", "codebuild:BatchGetBuilds"]
    resources = [aws_codebuild_project.this.arn]
  }
  dynamic "statement" {
    for_each = var.approval_sns_topic_arn == null ? [] : [1]
    content {
      actions   = ["sns:Publish"]
      resources = [var.approval_sns_topic_arn]
    }
  }
}

data "aws_iam_policy_document" "codebuild" {
  statement {
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.this.arn}:*"]
  }
  statement {
    actions   = ["s3:GetObject", "s3:PutObject"]
    resources = ["${aws_s3_bucket.artifacts.arn}/*"]
  }
  statement {
    actions   = local.codecommit ? ["codecommit:GitPull"] : ["codeconnections:UseConnection", "codestar-connections:UseConnection"]
    resources = local.codecommit ? values(local.repo_arn) : [local.connection]
  }
  statement {
    actions   = ["dynamodb:Scan"]
    resources = [format(local.arn, "dynamodb", "table/${local.ssm["resources/ddb/aft-request-metadata-table-name"]}")]
  }
  statement {
    actions   = ["s3:ListBucket", "s3:GetObject"]
    resources = [local.plan_bucket, "${local.plan_bucket}/*"]
  }
  statement {
    actions   = ["kms:Decrypt"]
    resources = [data.aws_kms_alias.aft.target_key_arn]
    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["dynamodb.${data.aws_region.this.region}.amazonaws.com", "s3.${data.aws_region.this.region}.amazonaws.com"]
    }
  }
  statement {
    actions   = ["states:StartExecution"]
    resources = [data.aws_sfn_state_machine.invoke.arn]
  }
  statement {
    actions   = ["states:DescribeExecution", "states:GetExecutionHistory"]
    resources = [format(local.arn, "states", "execution:aft-invoke-customizations:*")]
  }
  statement {
    actions   = ["codepipeline:GetPipelineExecution", "codepipeline:ListActionExecutions"]
    resources = [format(local.arn, "codepipeline", "*-customizations-pipeline")]
  }
  statement {
    actions   = ["codepipeline:ListPipelineExecutions"] # AFT pipelines and all trigger pipelines (apply guard)
    resources = [format(local.arn, "codepipeline", "*")]
  }
  statement {
    actions   = ["tag:GetResources"]
    resources = ["*"]
  }
}

data "aws_iam_policy_document" "events" {
  statement {
    actions   = ["codepipeline:StartPipelineExecution"]
    resources = [aws_codepipeline.this.arn]
  }
}

resource "aws_iam_role_policy" "this" {
  for_each = merge({
    codepipeline = data.aws_iam_policy_document.codepipeline.json
    codebuild    = data.aws_iam_policy_document.codebuild.json
  }, local.codecommit ? { events = data.aws_iam_policy_document.events.json } : {})
  name   = "${var.name}-${each.key}"
  role   = aws_iam_role.this[each.key].id
  policy = each.value
}

output "pipeline_name" {
  value = aws_codepipeline.this.name
}
