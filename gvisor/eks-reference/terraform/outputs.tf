output "cluster_name" {
  value = module.eks.cluster_name
}

output "region" {
  value = var.region
}

output "ecr_sandbox" {
  value = aws_ecr_repository.images["sandbox"].repository_url
}

output "ecr_agent_backend" {
  value = aws_ecr_repository.images["agent-backend"].repository_url
}

output "secret_llm_upstream_api_key" {
  value = aws_secretsmanager_secret.this["llm-gateway"].name
}

output "secret_github_app" {
  value = aws_secretsmanager_secret.this["agent-backend"].name
}
