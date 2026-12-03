#!/usr/bin/env bash
# Deploys the KodeKloud EKS cluster and joins the worker nodes.
# Usage: ./deploy-eks.sh [--install-cert-manager]
# Must be run with "source" or "." for check-environment.sh to export its variables
# into this script's shell; this script sources it internally.

set -euo pipefail

export AWS_REGION="us-east-1"
export AWS_DEFAULT_REGION="us-east-1"
CLUSTER_NAME="demo-eks"
REPO_URL="https://github.com/kodekloudhub/amazon-elastic-kubernetes-service-course"
REPO_DIR="amazon-elastic-kubernetes-service-course"
AUTH_CM_URL="https://s3.us-west-2.amazonaws.com/amazon-eks/cloudformation/2020-10-29/aws-auth-cm.yaml"
CERT_MANAGER_URL="https://github.com/cert-manager/cert-manager/releases/download/v1.20.2/cert-manager.yaml"

INSTALL_CERT_MANAGER=false
[[ "${1:-}" == "--install-cert-manager" ]] && INSTALL_CERT_MANAGER=true

for cmd in git terraform aws kubectl curl; do
  command -v "$cmd" >/dev/null || { echo "Missing required command: $cmd" >&2; exit 1; }
done

echo "==> Cloning repository"
if [[ ! -d "$REPO_DIR" ]]; then
  git clone "$REPO_URL"
fi
cd "$REPO_DIR/eks"

echo "==> Checking environment"
# Not under 'set -e/-u' here, since the check script may return non-zero or use unset vars.
set +eu
source check-environment.sh
check_rc=$?
set -eu
if [[ $check_rc -ne 0 ]]; then
  echo "check-environment.sh failed. Restart the lab and re-run." >&2
  exit 1
fi

echo "==> Checking for an existing cluster"
if aws eks describe-cluster --name "$CLUSTER_NAME" --region us-east-1 >/dev/null 2>&1; then
  if terraform state list 2>/dev/null | grep -q '^aws_eks_cluster\.'; then
    echo "Cluster '$CLUSTER_NAME' already exists and is tracked in this directory's Terraform state. Continuing."
  else
    echo "Cluster '$CLUSTER_NAME' already exists in us-east-1 but is not in this directory's Terraform state." >&2
    echo "Run from the directory where you first applied, or restart the lab / delete the leftover resources." >&2
    exit 1
  fi
fi

echo "==> Terraform init / plan / apply"
terraform init
terraform plan
terraform apply -auto-approve

echo "==> Reading Terraform outputs"
NODE_ASG=$(terraform output -raw NodeAutoScalingGroup)
NODE_ROLE=$(terraform output -raw NodeInstanceRole)
NODE_SG=$(terraform output -raw NodeSecurityGroup)
echo "NodeAutoScalingGroup = $NODE_ASG"
echo "NodeInstanceRole     = $NODE_ROLE"
echo "NodeSecurityGroup    = $NODE_SG"

echo "==> Updating kubeconfig"
aws eks update-kubeconfig --region us-east-1 --name "$CLUSTER_NAME"

echo "==> Preparing aws-auth ConfigMap"
curl -fsSL -O "$AUTH_CM_URL"
# '|' delimiter since the ARN contains '/'; escape '&' and '\' in the replacement.
ESCAPED_ROLE=$(printf '%s' "$NODE_ROLE" | sed -e 's/[&\\|]/\\&/g')
sed -i.bak "s|<ARN of instance role (not instance profile)>|${ESCAPED_ROLE}|" aws-auth-cm.yaml
rm -f aws-auth-cm.yaml.bak
grep -q "$NODE_ROLE" aws-auth-cm.yaml || { echo "Failed to insert role ARN" >&2; exit 1; }

kubectl apply -f aws-auth-cm.yaml

echo "==> Waiting for 3 nodes to become Ready (up to 5 minutes)"
for _ in $(seq 1 30); do
  ready=$(kubectl get nodes --no-headers 2>/dev/null | awk '$2=="Ready"' | wc -l)
  [[ "$ready" -ge 3 ]] && break
  sleep 10
done
kubectl get node -o wide
if [[ "$ready" -lt 3 ]]; then
  echo "Warning: only $ready node(s) Ready. Re-run 'kubectl get node -o wide' shortly." >&2
fi

if $INSTALL_CERT_MANAGER; then
  echo "==> Installing cert-manager"
  kubectl apply -f "$CERT_MANAGER_URL"
  kubectl wait --for=condition=Ready pod --all -n cert-manager --timeout=300s
fi

echo "==> Done"
