locals {
  secrets = {
    llm-gateway = {
      secret          = "llm-upstream-api-key"
      namespace       = "trusted"
      service_account = "llm-gateway"
    }
    agent-backend = {
      secret          = "github-app"
      namespace       = "trusted"
      service_account = "agent-backend"
    }
  }
}

resource "aws_secretsmanager_secret" "this" {
  for_each = local.secrets

  name                    = "${var.name}/${each.value.secret}"
  recovery_window_in_days = 0
}

data "aws_iam_policy_document" "pod_identity_trust" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "this" {
  for_each = local.secrets

  name               = "${var.name}-${each.key}"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_trust.json
}

resource "aws_iam_role_policy" "read_secret" {
  for_each = local.secrets

  role = aws_iam_role.this[each.key].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "secretsmanager:GetSecretValue"
      Resource = aws_secretsmanager_secret.this[each.key].arn
    }]
  })
}

resource "aws_eks_pod_identity_association" "this" {
  for_each = local.secrets

  cluster_name    = module.eks.cluster_name
  namespace       = each.value.namespace
  service_account = each.value.service_account
  role_arn        = aws_iam_role.this[each.key].arn
}
