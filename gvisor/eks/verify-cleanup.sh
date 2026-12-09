#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
source env.sh

echo "== EC2 instances of $CLUSTER_NAME (pending/running)"
aws ec2 describe-instances --region "$AWS_REGION" \
  --filters "Name=tag:eks:cluster-name,Values=$CLUSTER_NAME" Name=instance-state-name,Values=pending,running \
  --query 'Reservations[].Instances[].InstanceId' --output text

echo "== Leftover CloudFormation stacks"
aws cloudformation list-stacks --region "$AWS_REGION" \
  --stack-status-filter CREATE_COMPLETE UPDATE_COMPLETE DELETE_FAILED \
  --query "StackSummaries[?contains(StackName,'$CLUSTER_NAME')].StackName" --output text

echo "== ECR repository $IMAGE_REPO_NAME"
aws ecr describe-repositories --region "$AWS_REGION" --repository-names "$IMAGE_REPO_NAME" \
  --query 'repositories[].repositoryUri' --output text 2>/dev/null || true

echo "== Unattached EBS volumes (region-wide, may include unrelated ones)"
aws ec2 describe-volumes --region "$AWS_REGION" --filters Name=status,Values=available \
  --query 'Volumes[].VolumeId' --output text
