# --- Existing variables (keep your current declarations if they differ) ---
variable "function_name" { type = string }
variable "role_arn" { type = string }
variable "handler" { type = string }
variable "runtime" { type = string }
variable "s3_bucket" { type = string }
variable "s3_key" { type = string }

variable "dead_letter_config" {
  type    = object({ target_arn = string })
  default = null
}

variable "vpc_config" {
  type = object({
    security_group_ids = list(string)
    subnet_ids         = list(string)
  })
  default = null
}

variable "env_variables" {
  type    = map(string)
  default = {}
}

variable "layers" {
  type    = list(string)
  default = []
}

variable "code_signing_config_arn" {
  type    = string
  default = null
}

variable "permissions" {
  type = list(object({
    statement_id = string
    action       = string
    principal    = string
    source_arn   = string
  }))
  default = []
}

variable "tags" {
  type    = map(string)
  default = {}
}

# --- NEW (all optional, backward compatible) ---
variable "description" {
  description = "Lambda function description."
  type        = string
  default     = null
}

variable "memory_size" {
  description = "Memory in MB."
  type        = number
  default     = 128
}

variable "timeout" {
  description = "Timeout in seconds."
  type        = number
  default     = 3
}

variable "tracing_mode" {
  description = "X-Ray tracing mode (Active or PassThrough). Null disables the block."
  type        = string
  default     = null
}

variable "source_code_hash" {
  description = "Base64 SHA256 of the deployment package. Forces redeploy when the S3 object content changes."
  type        = string
  default     = null
}