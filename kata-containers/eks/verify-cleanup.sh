#!/usr/bin/env bash
# Run after `eksctl delete cluster`. Every list should be empty.
set -euo pipefail
source "$(dirname "$0")/env.sh"

echo "== Running/pending c5.metal instances"
aws ec2 describe-instances --region "$AWS_REGION" \
  --filters Name=instance-type,Values=c5.metal Name=instance-state-name,Values=pending,running \
  --query 'Reservations[].Instances[].InstanceId' --output text

echo "== Leftover CloudFormation stacks"
aws cloudformation list-stacks --region "$AWS_REGION" \
  --stack-status-filter CREATE_COMPLETE UPDATE_COMPLETE DELETE_FAILED \
  --query "StackSummaries[?contains(StackName,'$CLUSTER_NAME')].StackName" --output text

echo "== Unattached EBS volumes (region-wide, may include unrelated ones)"
aws ec2 describe-volumes --region "$AWS_REGION" --filters Name=status,Values=available \
  --query 'Volumes[].VolumeId' --output text
