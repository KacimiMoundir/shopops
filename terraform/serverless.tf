data "aws_instances" "nodes" {
  filter {
    name   = "tag:eks:cluster-name"
    values = ["eks-shopops"]
  }
  instance_state_names = ["running"]
}

data "archive_file" "incident_handler" {
  type        = "zip"
  source_file = "${path.module}/lambda/handler.py"
  output_path = "${path.module}/lambda/handler.zip"
}

# Bucket created via CLI (see README): the Learner Lab SCP blocks the
# object-lock read that the Terraform S3 resource performs.

resource "aws_sns_topic" "cpu_alerts" {
  name = "shopops-cpu-alerts"
}

resource "aws_lambda_function" "incident_handler" {
  function_name    = "shopops-incident-handler"
  role             = data.aws_iam_role.lab_role.arn
  handler          = "handler.lambda_handler"
  runtime          = "python3.12"
  filename         = data.archive_file.incident_handler.output_path
  source_code_hash = data.archive_file.incident_handler.output_base64sha256
  timeout          = 30

  environment {
    variables = {
      INCIDENTS_TABLE  = aws_dynamodb_table.incidents.name
      INCIDENTS_BUCKET = "shopops-incidents-kacimi-2026"
    }
  }
}

resource "aws_lambda_permission" "allow_sns" {
  statement_id  = "AllowSNSInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.incident_handler.function_name
  principal     = "sns.amazonaws.com"
  source_arn    = aws_sns_topic.cpu_alerts.arn
}

resource "aws_sns_topic_subscription" "lambda" {
  topic_arn = aws_sns_topic.cpu_alerts.arn
  protocol  = "lambda"
  endpoint  = aws_lambda_function.incident_handler.arn
}

resource "aws_cloudwatch_metric_alarm" "node_cpu_high" {
  alarm_name          = "shopops-node-cpu-high"
  alarm_description   = "Average EKS node CPU above 75%"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 1
  threshold           = 75
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.cpu_alerts.arn]

  # One raw metric per node instance (hidden), plus the averaged result
  dynamic "metric_query" {
    for_each = { for i, id in data.aws_instances.nodes.ids : "n${i}" => id }
    content {
      id          = metric_query.key
      return_data = false
      metric {
        metric_name = "CPUUtilization"
        namespace   = "AWS/EC2"
        period      = 300
        stat        = "Average"
        dimensions  = { InstanceId = metric_query.value }
      }
    }
  }

  metric_query {
    id          = "avg_cpu"
    expression  = "AVG(METRICS())"
    label       = "Node average CPU"
    return_data = true
  }
}