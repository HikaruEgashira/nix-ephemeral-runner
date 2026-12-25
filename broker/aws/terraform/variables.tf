variable "name" {
  description = "Prefix of every resource name."
  type        = string
  default     = "ephemeral-runners"
}

variable "event_bus_name" {
  description = "EventBridge bus that receives the GitHub App's workflow_job webhooks (for example from an EventBridge API destination or a webhook relay)."
  type        = string
}

variable "owners" {
  description = "Repository owners the host serves. Must equal services.ephemeral-runner.owners."
  type        = list(string)
}

variable "labels" {
  description = "Every label of the host: `nix eval --json .#nixosConfigurations.<host>.config.services.ephemeral-runner` piped through the flake's lib.labels, or written out."
  type        = list(string)
}

variable "label_prefix" {
  description = "services.ephemeral-runner.labelPrefix."
  type        = string
  default     = "self-"
}

variable "label_os" {
  description = "services.ephemeral-runner.labelOs."
  type        = string
  default     = "ubuntu-2404"
}

variable "unit_prefix" {
  description = "services.ephemeral-runner.unitPrefix: the broker accepts only runner names with this prefix."
  type        = string
  default     = "gh-job"
}

variable "app_id_parameter" {
  description = "SSM parameter (String) holding the GitHub App ID."
  type        = object({ name = string, arn = string })
}

variable "app_key_parameter" {
  description = "SSM parameter (SecureString) holding the GitHub App private key, base64-encoded PEM."
  type        = object({ name = string, arn = string })
}

variable "lent_apps" {
  description = "Owner => ARN of a function in another account that lends that owner's App tokens."
  type        = map(string)
  default     = {}
}

variable "forwarders" {
  description = "Account ID => role ARN allowed to put the lent owners' workflow_job events on the bus."
  type        = map(string)
  default     = {}
}

variable "host_ca_pem" {
  description = "PEM of the CA that signed the host certificate. Destroy the CA key after signing."
  type        = string
}

variable "host_cn" {
  description = "Subject CN of the host certificate; the host role trusts only this CN."
  type        = string
}

variable "permissions_boundary" {
  description = "Optional permissions boundary ARN for the roles this module creates."
  type        = string
  default     = null
}

variable "role_path" {
  description = "IAM path of the roles this module creates, for accounts whose deploy role may create roles only under a path."
  type        = string
  default     = "/"
  validation {
    condition     = can(regex("^/([!-.0-~]+/)*$", var.role_path))
    error_message = "role_path must begin and end with a slash."
  }
}

variable "sweep_interval_minutes" {
  description = "Owner => minutes between sweeps for lost webhooks. Without an entry, owners of this App are swept every 3 minutes and owners in lent_apps every 180. Each sweep lists workflow runs of every served repository, which the owner's audit log records as api.request."
  type        = map(number)
  default     = {}
  validation {
    condition     = alltrue([for minutes in values(var.sweep_interval_minutes) : minutes >= 3 && minutes <= 1440 && minutes % 3 == 0])
    error_message = "Each interval must be a multiple of 3 (the sweep schedule) from 3 to 1440 minutes."
  }
}

variable "repositories" {
  description = "Owner => names of the only repositories served for that owner (\"app\", not \"my-org/app\"). Owners without an entry are served for every repository their App reaches. The queue rule, the broker's operations and the sweep all apply it."
  type        = map(list(string))
  default     = {}
  validation {
    condition = alltrue([for names in values(var.repositories) :
    length(names) > 0 && alltrue([for name in names : can(regex("^[A-Za-z0-9._-]+$", name))])])
    error_message = "Each owner needs at least one repository, written as a name without its owner."
  }
}

variable "log_retention_days" {
  type    = number
  default = 14
}
