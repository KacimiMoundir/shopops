#!/usr/bin/env bash
# Teardown for the ShopOps Learner Lab session. Run from anywhere; paths are resolved from this file.
set -uo pipefail

REGION="us-east-1"
INCIDENT_BUCKET="shopops-incidents-kacimi-2026"   # created by CLI, not in Terraform state
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

echo "== 1. Kubernetes resources that create AWS load balancers and volumes"
kubectl delete svc --all -n retail --ignore-not-found || true
helm uninstall monitoring -n monitoring || true
kubectl delete pvc --all -n monitoring --ignore-not-found || true

echo "== 2. Incident bucket (outside Terraform state, so destroy will not remove it)"
aws s3 rm "s3://${INCIDENT_BUCKET}" --recursive --region "$REGION" || true
aws s3 rb "s3://${INCIDENT_BUCKET}" --region "$REGION" || true

echo "== 3. Terraform destroy (retry once: a first run can stop partway on a network error)"
cd "${ROOT}/terraform" || exit 1
terraform destroy -auto-approve || terraform destroy -auto-approve

echo "== 4. CLI verification (expect no output in every check)"
echo "-- EKS clusters:";        aws eks list-clusters --region "$REGION" --query 'clusters' --output text
echo "-- running EC2:";         aws ec2 describe-instances --region "$REGION" --filters Name=instance-state-name,Values=running,pending --query 'Reservations[].Instances[].InstanceId' --output text
echo "-- ELBv2 load balancers:"; aws elbv2 describe-load-balancers --region "$REGION" --query 'LoadBalancers[].LoadBalancerName' --output text
echo "-- classic ELBs:";        aws elb describe-load-balancers --region "$REGION" --query 'LoadBalancerDescriptions[].LoadBalancerName' --output text
echo "-- NAT gateways:";        aws ec2 describe-nat-gateways --region "$REGION" --filter Name=state,Values=available --query 'NatGateways[].NatGatewayId' --output text
echo "-- Terraform state list (expect empty):"; terraform state list || true
echo "Note: the Terraform state bucket and lock table were created by CLI and are kept on purpose (near-zero cost)."