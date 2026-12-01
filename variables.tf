variable "name" {
  description = "Pipeline name (also used for CodeBuild, IAM roles and log group)."
  type        = string
  validation {
    condition     = can(regex("^[A-Za-z0-9-]{1,50}$", var.name))
    error_message = "name: letters, digits and '-' only, max 50 characters."
  }
}

variable "type" {
  description = "account = triggered by aft-account-customizations, targets = accounts of the changed folders. global = triggered by aft-global-customizations, targets = OUs of each stage."
  type        = string
  validation {
    condition     = contains(["account", "global"], var.type)
    error_message = "type: \"account\" or \"global\"."
  }
}

variable "stages" {
  description = "Ordered stages. action: plan | approve | apply. ous (type = global only): target OUs of the stage as \"Name (ou-id)\", empty list = all AFT accounts."
  type = list(object({
    action = string
    ous    = optional(list(string), [])
  }))
  validation {
    condition     = length(var.stages) > 0 && alltrue([for s in var.stages : contains(["plan", "approve", "apply"], s.action)])
    error_message = "stages: at least one stage; action must be plan, approve or apply."
  }
}

variable "account_name_patterns" {
  description = "type = account only: glob patterns on the AFT account name (e.g. [\"aws-*-prod\"]). Only matching accounts are targeted, so separate pipelines can use different stages per account group."
  type        = list(string)
  default     = ["*"]
}

variable "account_shared_paths" {
  description = "Optional, type = global only: folders of the account customizations repo holding shared code (e.g. [\"modules\"]). A push under them also starts this pipeline, which runs its OU stages (global + account customizations)."
  type        = list(string)
  default     = []
}

variable "revision_check" {
  description = "on = stages protecting an approval fail if commits relevant to their accounts arrived after the plan; off = only log a warning (use when merge requests are the content review and the approval only decides when to apply)."
  type        = string
  default     = "on"
  validation {
    condition     = contains(["on", "off"], var.revision_check)
    error_message = "revision_check: \"on\" or \"off\"."
  }
}

variable "approval_sns_topic_arn" {
  description = "Optional: SNS topic notified on every manual approval."
  type        = string
  default     = null
}
