data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

resource "random_string" "suffix" {
  length  = 6
  special = false
  upper   = false
}

locals {
  account_id = data.aws_caller_identity.current.account_id
  region     = data.aws_region.current.region

  name_prefix = "${var.project_name}-${var.environment}"

  raw_bucket_name = coalesce(
    var.raw_audio_bucket_name,
    "${local.name_prefix}-raw-audio-${local.account_id}-${random_string.suffix.result}"
  )

  transcripts_bucket_name = coalesce(
    var.transcripts_bucket_name,
    "${local.name_prefix}-transcripts-${local.account_id}-${random_string.suffix.result}"
  )

  dynamodb_table_name = coalesce(
    var.dynamodb_table_name,
    "${local.name_prefix}-metadata"
  )

  eventbridge_rule_name = "${local.name_prefix}-transcribe-state-change"

  # Deterministic ARNs to decouple cross-module resource policies and avoid cycles
  raw_audio_bucket_arn = "arn:aws:s3:::${local.raw_bucket_name}"
  eventbridge_rule_arn = "arn:aws:events:${local.region}:${local.account_id}:rule/${local.eventbridge_rule_name}"
}

# ------------------------------------------------------------------------------
# 1. KMS Module
# ------------------------------------------------------------------------------
module "kms" {
  source = "./modules/kms"

  enabled                 = var.use_kms_cmk
  name_prefix             = local.name_prefix
  account_id              = local.account_id
  region                  = local.region
  deletion_window_in_days = var.kms_key_deletion_window_in_days
  tags                    = var.tags
}

# ------------------------------------------------------------------------------
# 2. SQS Modules
# ------------------------------------------------------------------------------
module "ingestion" {
  source = "./modules/sqs"

  name       = "${local.name_prefix}-ingestion"
  queue_role = "IngestionQueue"

  visibility_timeout_seconds    = var.sqs_ingestion_visibility_timeout
  message_retention_seconds     = var.sqs_message_retention_seconds
  dlq_message_retention_seconds = var.dlq_message_retention_seconds
  max_receive_count             = var.sqs_max_receive_count
  kms_master_key_id             = var.use_kms_cmk ? module.kms.key_id : null

  allowed_senders = [
    {
      sid        = "AllowS3BucketNotifications"
      service    = "s3.amazonaws.com"
      source_arn = local.raw_audio_bucket_arn
    }
  ]

  tags = var.tags
}

module "processing" {
  source = "./modules/sqs"

  name       = "${local.name_prefix}-processing"
  queue_role = "ProcessingQueue"

  visibility_timeout_seconds    = var.sqs_processing_visibility_timeout
  message_retention_seconds     = var.sqs_message_retention_seconds
  dlq_message_retention_seconds = var.dlq_message_retention_seconds
  max_receive_count             = var.sqs_max_receive_count
  kms_master_key_id             = var.use_kms_cmk ? module.kms.key_id : null

  allowed_senders = [
    {
      sid        = "AllowEventBridgeStateChangeNotifications"
      service    = "events.amazonaws.com"
      source_arn = local.eventbridge_rule_arn
    }
  ]

  tags = var.tags
}

# ------------------------------------------------------------------------------
# 3. S3 Module (Buckets + Lambda Deployment Artifacts)
# ------------------------------------------------------------------------------
data "archive_file" "dispatcher_zip" {
  type        = "zip"
  source_file = "${path.root}/../src/dispatcher/handler.py"
  output_path = "${path.root}/build/dispatcher.zip"
}

data "archive_file" "processor_zip" {
  type        = "zip"
  source_file = "${path.root}/../src/processor/handler.py"
  output_path = "${path.root}/build/processor.zip"
}

module "s3" {
  source = "./modules/s3"

  raw_bucket_name         = local.raw_bucket_name
  transcripts_bucket_name = local.transcripts_bucket_name
  environment             = var.environment
  kms_key_arn             = module.kms.key_arn
  ingestion_queue_arn     = module.ingestion.queue_arn
  tags                    = var.tags

  objects = {
    dispatcher = {
      key         = "lambda/${local.name_prefix}-dispatcher/${data.archive_file.dispatcher_zip.output_md5}.zip"
      source      = data.archive_file.dispatcher_zip.output_path
      source_hash = data.archive_file.dispatcher_zip.output_md5
    }
    processor = {
      key         = "lambda/${local.name_prefix}-processor/${data.archive_file.processor_zip.output_md5}.zip"
      source      = data.archive_file.processor_zip.output_path
      source_hash = data.archive_file.processor_zip.output_md5
    }
  }
}

# ------------------------------------------------------------------------------
# 4. DynamoDB Module
# ------------------------------------------------------------------------------
module "dynamodb" {
  source = "./modules/dynamodb"

  table_name         = local.dynamodb_table_name
  billing_mode       = var.dynamodb_billing_mode
  read_capacity      = var.dynamodb_read_capacity
  write_capacity     = var.dynamodb_write_capacity
  kms_key_arn        = module.kms.key_arn
  ttl_attribute_name = "ttl_timestamp"
  ttl_enabled        = true
  tags               = var.tags
}

# ------------------------------------------------------------------------------
# 5. IAM Roles & Policies (via modules/iam)
# ------------------------------------------------------------------------------
module "transcribe_data_access_role" {
  source = "./modules/iam"

  role_name        = "${local.name_prefix}-transcribe-access-role"
  role_description = "Service role assumed by Amazon Transcribe to read raw audio and write transcripts"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRole"
        Effect = "Allow"
        Principal = {
          Service = "transcribe.amazonaws.com"
        }
      }
    ]
  })

  policy_name        = "${local.name_prefix}-transcribe-access-policy"
  policy_description = "Allows Amazon Transcribe to read audio from Raw Bucket and write output to Transcripts Bucket"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [
        {
          Sid    = "S3RawBucketRead"
          Effect = "Allow"
          Action = [
            "s3:GetObject",
            "s3:ListBucket"
          ]
          Resource = [
            module.s3.raw_audio_bucket_arn,
            "${module.s3.raw_audio_bucket_arn}/*"
          ]
        },
        {
          Sid    = "S3TranscriptsBucketWrite"
          Effect = "Allow"
          Action = [
            "s3:PutObject",
            "s3:GetObject",
            "s3:ListBucket"
          ]
          Resource = [
            module.s3.transcripts_bucket_arn,
            "${module.s3.transcripts_bucket_arn}/*"
          ]
        }
      ],
      var.use_kms_cmk ? [
        {
          Sid    = "KMSAccessForTranscribe"
          Effect = "Allow"
          Action = [
            "kms:Decrypt",
            "kms:GenerateDataKey*"
          ]
          Resource = module.kms.key_arn
        }
      ] : []
    )
  })

  tags = merge(var.tags, { Name = "${local.name_prefix}-transcribe-access-role" })
}

module "dispatcher_lambda_role" {
  source = "./modules/iam"

  role_name        = "${local.name_prefix}-dispatcher-role"
  role_description = "Execution role for the Job Dispatcher Lambda function"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRole"
        Effect = "Allow"
        Principal = {
          Service = "lambda.amazonaws.com"
        }
      }
    ]
  })

  policy_name        = "${local.name_prefix}-dispatcher-policy"
  policy_description = "Allows Job Dispatcher Lambda to interact with SQS, S3, Transcribe, and KMS"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [
        {
          Sid    = "CloudWatchLogsAccess"
          Effect = "Allow"
          Action = [
            "logs:CreateLogStream",
            "logs:PutLogEvents"
          ]
          Resource = "arn:aws:logs:${local.region}:${local.account_id}:log-group:/aws/lambda/${local.name_prefix}-dispatcher:*"
        },
        {
          Sid    = "SQSConsumerAccess"
          Effect = "Allow"
          Action = [
            "sqs:ReceiveMessage",
            "sqs:DeleteMessage",
            "sqs:GetQueueAttributes"
          ]
          Resource = module.ingestion.queue_arn
        },
        {
          Sid    = "S3AudioReadAccess"
          Effect = "Allow"
          Action = [
            "s3:GetObject",
            "s3:GetObjectVersion"
          ]
          Resource = "${module.s3.raw_audio_bucket_arn}/*"
        },
        {
          Sid    = "TranscribeJobManagement"
          Effect = "Allow"
          Action = [
            "transcribe:StartTranscriptionJob",
            "transcribe:GetTranscriptionJob",
            "transcribe:TagResource"
          ]
          Resource = "arn:aws:transcribe:${local.region}:${local.account_id}:transcription-job/*"
        },
        {
          Sid      = "PassTranscribeExecutionRole"
          Effect   = "Allow"
          Action   = "iam:PassRole"
          Resource = module.transcribe_data_access_role.arn
        },
        {
          Sid    = "XRayTracing"
          Effect = "Allow"
          Action = [
            "xray:PutTraceSegments",
            "xray:PutTelemetryRecords"
          ]
          Resource = "*"
        }
      ],
      var.use_kms_cmk ? [
        {
          Sid    = "KMSDecryptAndGenerate"
          Effect = "Allow"
          Action = [
            "kms:Decrypt",
            "kms:GenerateDataKey*"
          ]
          Resource = module.kms.key_arn
        }
      ] : []
    )
  })

  tags = merge(var.tags, { Name = "${local.name_prefix}-dispatcher-role" })
}

module "processor_lambda_role" {
  source = "./modules/iam"

  role_name        = "${local.name_prefix}-processor-role"
  role_description = "Execution role for the Job Processor & Bedrock Summarizer Lambda function"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRole"
        Effect = "Allow"
        Principal = {
          Service = "lambda.amazonaws.com"
        }
      }
    ]
  })

  policy_name        = "${local.name_prefix}-processor-policy"
  policy_description = "Allows Processor Lambda to access SQS, S3, Transcribe, Bedrock, DynamoDB, and KMS"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [
        {
          Sid    = "CloudWatchLogsAccess"
          Effect = "Allow"
          Action = [
            "logs:CreateLogStream",
            "logs:PutLogEvents"
          ]
          Resource = "arn:aws:logs:${local.region}:${local.account_id}:log-group:/aws/lambda/${local.name_prefix}-processor:*"
        },
        {
          Sid    = "SQSConsumerAccess"
          Effect = "Allow"
          Action = [
            "sqs:ReceiveMessage",
            "sqs:DeleteMessage",
            "sqs:GetQueueAttributes"
          ]
          Resource = module.processing.queue_arn
        },
        {
          Sid    = "S3TranscriptReadAndAnalyticsWrite"
          Effect = "Allow"
          Action = [
            "s3:GetObject",
            "s3:PutObject"
          ]
          Resource = "${module.s3.transcripts_bucket_arn}/*"
        },
        {
          Sid    = "TranscribeMetadataRead"
          Effect = "Allow"
          Action = [
            "transcribe:GetTranscriptionJob"
          ]
          Resource = "arn:aws:transcribe:${local.region}:${local.account_id}:transcription-job/*"
        },
        {
          Sid    = "BedrockModelInvocation"
          Effect = "Allow"
          Action = [
            "bedrock:InvokeModel",
            "bedrock:InvokeModelWithResponseStream"
          ]
          Resource = [
            "arn:aws:bedrock:*::foundation-model/*",
            "arn:aws:bedrock:*:*:inference-profile/*"
          ]
        },
        {
          Sid    = "DynamoDBAnalyticsWrite"
          Effect = "Allow"
          Action = [
            "dynamodb:PutItem",
            "dynamodb:UpdateItem",
            "dynamodb:GetItem",
            "dynamodb:Query"
          ]
          Resource = [
            module.dynamodb.table_arn,
            "${module.dynamodb.table_arn}/index/*"
          ]
        },
        {
          Sid    = "XRayTracing"
          Effect = "Allow"
          Action = [
            "xray:PutTraceSegments",
            "xray:PutTelemetryRecords"
          ]
          Resource = "*"
        }
      ],
      var.use_kms_cmk ? [
        {
          Sid    = "KMSDecryptAndGenerate"
          Effect = "Allow"
          Action = [
            "kms:Decrypt",
            "kms:GenerateDataKey*",
            "kms:Encrypt"
          ]
          Resource = module.kms.key_arn
        }
      ] : []
    )
  })

  tags = merge(var.tags, { Name = "${local.name_prefix}-processor-role" })
}

# ------------------------------------------------------------------------------
# 6. Lambda Deployment & Event Source Mappings
# ------------------------------------------------------------------------------
module "dispatcher_lambda" {
  source = "./modules/lambda"

  function_name = "${local.name_prefix}-dispatcher"
  description   = "Validates uploaded audio from Ingestion SQS and starts Amazon Transcribe batch job with diarization"
  role_arn      = module.dispatcher_lambda_role.arn
  runtime       = "python3.12"
  handler       = "handler.lambda_handler"
  memory_size   = var.dispatcher_lambda_memory
  timeout       = var.dispatcher_lambda_timeout
  tracing_mode  = "Active"

  s3_bucket        = module.s3.objects["dispatcher"].bucket
  s3_key           = module.s3.objects["dispatcher"].key
  source_code_hash = data.archive_file.dispatcher_zip.output_base64sha256

  env_variables = {
    TRANSCRIPTS_BUCKET  = module.s3.transcripts_bucket_id
    TRANSCRIBE_ROLE_ARN = module.transcribe_data_access_role.arn
    LANGUAGE_CODE       = var.transcribe_language_code
    ENABLE_LANGUAGE_ID  = tostring(var.transcribe_enable_language_id)
    MAX_SPEAKER_LABELS  = tostring(var.transcribe_max_speakers)
    ENVIRONMENT         = var.environment
    LOG_LEVEL           = "INFO"
  }

  tags = merge(var.tags, { Role = "JobDispatcher" })
}

resource "aws_lambda_event_source_mapping" "dispatcher_sqs" {
  event_source_arn                   = module.ingestion.queue_arn
  function_name                      = module.dispatcher_lambda.function_arn
  batch_size                         = 5
  maximum_batching_window_in_seconds = 10
  function_response_types            = ["ReportBatchItemFailures"]

  scaling_config {
    maximum_concurrency = 50
  }
}

module "processor_lambda" {
  source = "./modules/lambda"

  function_name = "${local.name_prefix}-processor"
  description   = "Processes Transcribe completion events, parses diarization, generates Bedrock GenAI analytics, and persists to S3 and DynamoDB"
  role_arn      = module.processor_lambda_role.arn
  runtime       = "python3.12"
  handler       = "handler.lambda_handler"
  memory_size   = var.processor_lambda_memory
  timeout       = var.processor_lambda_timeout
  tracing_mode  = "Active"

  s3_bucket        = module.s3.objects["processor"].bucket
  s3_key           = module.s3.objects["processor"].key
  source_code_hash = data.archive_file.processor_zip.output_base64sha256

  env_variables = {
    TRANSCRIPTS_BUCKET  = module.s3.transcripts_bucket_id
    DYNAMODB_TABLE_NAME = module.dynamodb.table_name
    BEDROCK_MODEL_ID    = var.bedrock_model_id
    BEDROCK_MAX_TOKENS  = tostring(var.bedrock_max_tokens)
    BEDROCK_TEMPERATURE = tostring(var.bedrock_temperature)
    TTL_RETENTION_DAYS  = tostring(var.dynamodb_ttl_days)
    LOG_LEVEL           = "INFO"
  }

  tags = merge(var.tags, { Role = "JobProcessor" })
}

resource "aws_lambda_event_source_mapping" "processor_sqs" {
  event_source_arn                   = module.processing.queue_arn
  function_name                      = module.processor_lambda.function_arn
  batch_size                         = 5
  maximum_batching_window_in_seconds = 10
  function_response_types            = ["ReportBatchItemFailures"]

  scaling_config {
    maximum_concurrency = 50
  }
}

# ------------------------------------------------------------------------------
# 6. EventBridge Module
# ------------------------------------------------------------------------------
module "eventbridge" {
  source = "./modules/eventbridge"

  rule_name            = local.eventbridge_rule_name
  processing_queue_arn = module.processing.queue_arn
  processing_dlq_arn   = module.processing.dlq_arn
  tags                 = var.tags
}

# ------------------------------------------------------------------------------
# 7. SNS Alerts, CloudWatch Log Groups, Alarms & Dashboard
# ------------------------------------------------------------------------------
module "alerts_sns" {
  count  = var.create_alarm_sns_topic ? 1 : 0
  source = "./modules/sns"

  topic_name = "${local.name_prefix}-alerts"
  subscriptions = [
    for email in var.alarm_email_endpoints : {
      protocol = "email"
      endpoint = email
    }
  ]
  tags = merge(var.tags, { Role = "OperationalAlerts" })
}

locals {
  all_alarm_actions = concat(
    var.create_alarm_sns_topic ? [module.alerts_sns[0].topic_arn] : [],
    var.alarm_sns_topic_arns
  )
}

module "dispatcher_log_group" {
  source = "./modules/cloudwatch/cloudwatch-log-group"

  log_group_name    = "/aws/lambda/${module.dispatcher_lambda.function_name}"
  retention_in_days = var.log_retention_in_days
  skip_destroy      = var.environment == "production"
  tags              = var.tags
}

module "processor_log_group" {
  source = "./modules/cloudwatch/cloudwatch-log-group"

  log_group_name    = "/aws/lambda/${module.processor_lambda.function_name}"
  retention_in_days = var.log_retention_in_days
  skip_destroy      = var.environment == "production"
  tags              = var.tags
}

module "ingestion_dlq_alarm" {
  source = "./modules/cloudwatch/cloudwatch-alarm"

  alarm_name          = "${local.name_prefix}-ingestion-dlq-messages"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 1
  metric_name         = "ApproximateNumberOfMessagesVisible"
  namespace           = "AWS/SQS"
  period              = 60
  statistic           = "Maximum"
  threshold           = 0
  alarm_description   = "Poison pill detected in Ingestion Dead Letter Queue (${module.ingestion.dlq_name})"
  alarm_actions       = local.all_alarm_actions
  ok_actions          = local.all_alarm_actions

  dimensions = {
    QueueName = module.ingestion.dlq_name
  }
}

module "processing_dlq_alarm" {
  source = "./modules/cloudwatch/cloudwatch-alarm"

  alarm_name          = "${local.name_prefix}-processing-dlq-messages"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 1
  metric_name         = "ApproximateNumberOfMessagesVisible"
  namespace           = "AWS/SQS"
  period              = 60
  statistic           = "Maximum"
  threshold           = 0
  alarm_description   = "Unprocessable event detected in Processing Dead Letter Queue (${module.processing.dlq_name})"
  alarm_actions       = local.all_alarm_actions
  ok_actions          = local.all_alarm_actions

  dimensions = {
    QueueName = module.processing.dlq_name
  }
}

module "dispatcher_errors_alarm" {
  source = "./modules/cloudwatch/cloudwatch-alarm"

  alarm_name          = "${local.name_prefix}-dispatcher-lambda-errors"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 1
  metric_name         = "Errors"
  namespace           = "AWS/Lambda"
  period              = 300
  statistic           = "Sum"
  threshold           = 0
  alarm_description   = "Errors encountered in Dispatcher Lambda (${module.dispatcher_lambda.function_name})"
  alarm_actions       = local.all_alarm_actions
  ok_actions          = []

  dimensions = {
    FunctionName = module.dispatcher_lambda.function_name
  }
}

module "processor_errors_alarm" {
  source = "./modules/cloudwatch/cloudwatch-alarm"

  alarm_name          = "${local.name_prefix}-processor-lambda-errors"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 1
  metric_name         = "Errors"
  namespace           = "AWS/Lambda"
  period              = 300
  statistic           = "Sum"
  threshold           = 0
  alarm_description   = "Errors encountered in Processor Lambda (${module.processor_lambda.function_name})"
  alarm_actions       = local.all_alarm_actions
  ok_actions          = []

  dimensions = {
    FunctionName = module.processor_lambda.function_name
  }
}

module "pipeline_dashboard" {
  source = "./modules/cloudwatch/cloudwatch-dashboard"

  dashboard_name = "${local.name_prefix}-overview"

  dashboard_body = jsonencode({
    widgets = [
      {
        type   = "metric"
        x      = 0
        y      = 0
        width  = 12
        height = 6
        properties = {
          metrics = [
            ["AWS/SQS", "ApproximateNumberOfMessagesVisible", "QueueName", module.ingestion.queue_name, { label = "Ingestion Queue Depth" }],
            ["AWS/SQS", "ApproximateNumberOfMessagesVisible", "QueueName", module.ingestion.dlq_name, { color = "#d62728", label = "Ingestion DLQ Depth" }]
          ]
          view    = "timeSeries"
          stacked = false
          region  = local.region
          title   = "Ingestion SQS Queue & DLQ Depth"
          period  = 60
        }
      },
      {
        type   = "metric"
        x      = 12
        y      = 0
        width  = 12
        height = 6
        properties = {
          metrics = [
            ["AWS/SQS", "ApproximateNumberOfMessagesVisible", "QueueName", module.processing.queue_name, { label = "Processing Queue Depth" }],
            ["AWS/SQS", "ApproximateNumberOfMessagesVisible", "QueueName", module.processing.dlq_name, { color = "#d62728", label = "Processing DLQ Depth" }]
          ]
          view    = "timeSeries"
          stacked = false
          region  = local.region
          title   = "Processing SQS Queue & DLQ Depth"
          period  = 60
        }
      },
      {
        type   = "metric"
        x      = 0
        y      = 6
        width  = 12
        height = 6
        properties = {
          metrics = [
            ["AWS/Lambda", "Invocations", "FunctionName", module.dispatcher_lambda.function_name, { stat = "Sum", label = "Invocations" }],
            ["AWS/Lambda", "Errors", "FunctionName", module.dispatcher_lambda.function_name, { stat = "Sum", color = "#d62728", label = "Errors" }],
            ["AWS/Lambda", "Throttles", "FunctionName", module.dispatcher_lambda.function_name, { stat = "Sum", color = "#ff7f0e", label = "Throttles" }]
          ]
          view    = "timeSeries"
          stacked = false
          region  = local.region
          title   = "Dispatcher Lambda Invocations & Faults"
          period  = 60
        }
      },
      {
        type   = "metric"
        x      = 12
        y      = 6
        width  = 12
        height = 6
        properties = {
          metrics = [
            ["AWS/Lambda", "Invocations", "FunctionName", module.processor_lambda.function_name, { stat = "Sum", label = "Invocations" }],
            ["AWS/Lambda", "Errors", "FunctionName", module.processor_lambda.function_name, { stat = "Sum", color = "#d62728", label = "Errors" }],
            ["AWS/Lambda", "Duration", "FunctionName", module.processor_lambda.function_name, { stat = "Average", label = "Avg Duration (ms)" }]
          ]
          view    = "timeSeries"
          stacked = false
          region  = local.region
          title   = "Processor Lambda Invocations, Duration & Faults"
          period  = 60
        }
      }
    ]
  })
}