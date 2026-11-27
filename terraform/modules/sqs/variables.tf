variable "name" {
  description = "Base name. Queues are named \"<name>-queue\" and \"<name>-dlq\"."
  type        = string
}

variable "queue_role" {
  description = "Value of the Role tag on the main queue (e.g. IngestionQueue)."
  type        = string
  default     = "Queue"
}

variable "visibility_timeout_seconds" {
  description = "Visibility timeout of the main queue. Should be >= 6x the consuming Lambda timeout."
  type        = number
  default     = 30
}

variable "message_retention_seconds" {
  description = "Message retention of the main queue."
  type        = number
  default     = 345600 # 4 days
}

variable "dlq_message_retention_seconds" {
  description = "Message retention of the dead-letter queue."
  type        = number
  default     = 1209600 # 14 days
}

variable "max_receive_count" {
  description = "Number of receives before a message is moved to the DLQ."
  type        = number
  default     = 5
}

variable "kms_master_key_id" {
  description = "KMS key ID/ARN/alias for SSE. If null, SQS-managed SSE is used."
  type        = string
  default     = null
}

variable "allowed_senders" {
  description = <<-EOT
    AWS service principals allowed to send messages to the main queue,
    each restricted to a source ARN (aws:SourceArn).
    Example: [{ sid = "AllowS3", service = "s3.amazonaws.com", source_arn = "arn:aws:s3:::my-bucket" }]
    Leave empty to create no queue policy.
  EOT
  type = list(object({
    sid        = string
    service    = string
    source_arn = string
  }))
  default = []
}

variable "tags" {
  description = "Tags applied to all resources."
  type        = map(string)
  default     = {}
}