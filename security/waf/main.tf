################################################################################
# AWS WAF (Web Application Firewall) Module
#
# Purpose: Protect web applications from common web exploits and attacks
#          using AWS WAFv2 with managed rule groups and custom rules.
#
# Components:
#   1. waf.tf                    - Web ACL with managed rule groups
#   2. waf_logging.tf            - S3 bucket for WAF logs
#   3. waf_firehose.tf           - Kinesis Firehose delivery stream
#   4. waf_firehose_iam.tf       - IAM roles for Firehose
#   5. waf_log_router_lambda.tf  - Lambda for intelligent log routing
#   6. bucket.tf                 - S3 bucket configuration (if separate)
#
# Features:
#   - AWS Managed Rule Groups (OWASP Top 10, SQL injection, XSS, etc.)
#   - Rate limiting (DDoS protection)
#   - Intelligent log routing (blocked vs allowed requests)
#   - Cost-optimized log retention (90 days blocked, 7 days allowed)
#   - Real-time metrics and CloudWatch dashboards
#   - Kinesis Firehose for log delivery
#
# Protection Layers:
#   Phase 1: Baseline protection (enabled by default)
#     - Core Rule Set (OWASP Top 10)
#     - Known Bad Inputs
#     - SQL Injection
#     - IP Reputation List
#     - Rate Limiting
#
#   Phase 2: Stack-specific rules (conditional)
#     - WordPress, PHP, Linux, Windows rules
#     - Enable based on application stack
#
#   Phase 3: Advanced protection (paid)
#     - Bot Control ($10/month + usage)
#     - Account Takeover Prevention ($10/month + usage)
#     - Account Creation Fraud Prevention ($10/month + usage)
#
# WCU (Web ACL Capacity Units) Management:
#   - Maximum: 1500 WCU per Web ACL
#   - Current baseline: ~1325 WCU
#   - Always calculate total before adding rules
#
# Cost Impact:
#   - WAF: $5/month + $1 per million requests
#   - Managed rules: Free (AWS managed)
#   - Bot Control: $10/month + $1 per million requests
#   - ATP/ACFP: $10/month + $1 per 1,000 login attempts
#   - Logging: S3 storage + Firehose delivery (~$2-5/month)
#   Typical production: $10-30/month (without paid features)
################################################################################

################################################################################
# Data Sources
################################################################################

data "aws_region" "current" {}
data "aws_caller_identity" "current" {}

################################################################################
# Locals
################################################################################

locals {
  resource_prefix       = var.env
  frontend_alb_key_name = var.alb_name != null ? var.alb_name : "app-alb"

  # When a central (cross-account) bucket name is provided, use it directly.
  # Otherwise fall back to the local bucket created in bucket.tf.
  # The central bucket must already have a resource policy allowing Firehose
  # from this account to deliver logs — this module does not manage that policy.
  using_local_bucket = var.central_s3_bucket_name == null

  # Resolved bucket name — used in outputs and IAM policy resources.
  effective_s3_bucket_name = local.using_local_bucket ? (
    var.enable_waf_logging ? "${var.env}-${var.project_id}-${local.frontend_alb_key_name}-waf-logs" : null
  ) : var.central_s3_bucket_name

  # Resolved bucket ARN — used directly in Firehose and IAM policy.
  effective_s3_bucket_arn = local.using_local_bucket ? (
    var.enable_waf_logging ? aws_s3_bucket.waf_logs[0].arn : null
  ) : "arn:aws:s3:::${var.central_s3_bucket_name}"

  # Rate limiting: switch from per-IP to CUSTOM_KEYS only when headers are provided.
  rate_limit_use_custom_keys = length(var.rate_limit_custom_key_headers) > 0
  rate_limit_use_trusted_ips = local.rate_limit_use_custom_keys && length(var.rate_limit_custom_key_source_ips) > 0

  # Conditions that, if NOT met, send a request to the per-IP fallback rule.
  rate_limit_fallback_conditions = concat(
    local.rate_limit_use_trusted_ips ? [{ type = "ip", name = "" }] : [],
    [for h in var.rate_limit_custom_key_headers : { type = "header", name = h }]
  )
}

################################################################################
# NOTE: All module logic is split into separate files:
#
# - waf.tf: Web ACL definition with all managed rule groups
# - waf_logging.tf: S3 bucket for WAF logs with lifecycle policies
# - waf_firehose.tf: Kinesis Firehose delivery stream
# - waf_firehose_iam.tf: IAM roles and policies for Firehose
# - waf_log_router_lambda.tf: Lambda function for log routing
#
# This separation improves maintainability and makes it easier to enable/disable
# specific components via variables.
################################################################################

