# ShopOps: Automated Deployment of an E-commerce Platform on Amazon EKS

DevOps & AWS Cloud mini-project, University of Constantine 2, NTIC Faculty.
Supervisor: Prof. Meriem Belguidoum. Student: Mohamed Moundir Kacimi.

Runs in the AWS Academy Learner Lab (us-east-1). The application is the AWS Containers retail sample store (`aws-containers/retail-store-sample-app`). This repository holds the infrastructure, CI/CD, monitoring and serverless code that operates it.

## 1. Architecture

| Layer | Components | Where defined |
|---|---|---|
| Network | VPC 10.0.0.0/16, 2 public subnets (2 AZs), internet gateway, route table. No NAT gateway (cost). | `terraform/network.tf` |
| Compute | EKS 1.35, 2 x t3.medium managed nodes (min 1, max 3), role `LabRole` | `terraform/main.tf` |
| Access | EKS `API_AND_CONFIG_MAP` mode, access entries for `LabRole` (Jenkins) and the operator session role, both `AmazonEKSClusterAdminPolicy` | `terraform/main.tf` |
| Application | Retail store: `ui`, `catalog`, `carts`, `orders`, `checkout` in namespace `retail`, plus in-cluster MySQL, PostgreSQL, RabbitMQ, Redis and a DynamoDB emulator | upstream `kubernetes.yaml` |
| Data | DynamoDB `shopops-carts`, `shopops-incidents`; ECR repo `retail-ui`; state bucket and lock table | Terraform / CLI bootstrap |
| CI/CD | Jenkins on EC2 (t3.medium, Amazon Linux 2023, Java 21, Docker, kubectl 1.35, Trivy 0.76). Pipeline: Build, Trivy scan, ECR push, `kubectl set image`, rollout status | `terraform/jenkins.tf`, `Jenkinsfile` |
| Monitoring | kube-prometheus-stack in namespace `monitoring` (Prometheus, Alertmanager, Grafana, node exporters). Dashboard export and a tested `KubePodCrashLooping` alert | `monitoring-values.yaml`, `monitoring/` |
| Serverless | CloudWatch alarm on average node CPU (above 75%) -> SNS -> Python Lambda -> DynamoDB `shopops-incidents` row + JSON report in S3 | `terraform/serverless.tf`, `terraform/lambda/handler.py` |

Terraform state is remote: S3 bucket `shopops-tfstate-<your-name>-<year>` with versioning, and DynamoDB table `shopops-tf-lock` for locking. Both are created by the CLI in Step 1, outside Terraform, so `terraform destroy` never deletes them.

## 2. Repository layout

```
terraform/            Terraform configuration (run all commands from this folder)
  backend.tf          S3 remote state + DynamoDB lock
  network.tf          VPC, subnets, IGW, routing
  main.tf             ECR, DynamoDB tables, EKS, node group, access entries
  jenkins.tf          Jenkins EC2, security group, user-data bootstrap
  serverless.tf       SNS topic, CloudWatch alarm, Lambda, subscription
  lambda/handler.py   Incident handler (DynamoDB + S3)
Jenkinsfile           CI/CD pipeline (Build, Trivy, ECR push, EKS deploy)
monitoring-values.yaml  Helm values for kube-prometheus-stack (emptyDir storage)
monitoring/           Exported Grafana dashboard (Kubernetes / Compute Resources / Namespace (Pods))
scripts/cleanup.sh    FinOps teardown script
```

## 3. Prerequisites

- AWS Academy Learner Lab session (start it, wait for the green dot, copy credentials into `~/.aws/credentials`, region `us-east-1`).
- Git Bash (Windows) or a Unix shell, with `aws` CLI v2, `terraform` >= 1.5, `kubectl` 1.35, `helm` v3 or v4, `python`.
- A GitHub fork of this repository.

## 4. Rebuild runbook

Each session starts with fresh Learner Lab credentials. Replace the placeholders (`<...>`) with your own values.

**Step 1: bootstrap (once per account, not per session)**
```bash
aws s3api create-bucket --bucket <state-bucket> --region us-east-1
aws s3api put-bucket-versioning --bucket <state-bucket> --versioning-configuration Status=Enabled
aws dynamodb create-table --table-name shopops-tf-lock \
  --attribute-definitions AttributeName=LockID,AttributeType=S \
  --key-schema AttributeName=LockID,KeyType=HASH \
  --billing-mode PAY_PER_REQUEST --region us-east-1
```
Then set `bucket` in `terraform/backend.tf` to your bucket name. Create the `$10` budget in the console (or from `scripts/bootstrap.sh`).

**Step 2: Jenkins SSH key (once per account)**
```bash
aws ec2 create-key-pair --key-name shopops-jenkins --region us-east-1 \
  --query "KeyMaterial" --output text > terraform/shopops-jenkins.pem
```
Keep `*.pem` out of Git (already in `.gitignore`).

**Step 3: set your IP**
```bash
curl -s https://checkip.amazonaws.com
```
Put that address in `my_ip_cidr` in `terraform/jenkins.tf` (`/32`), then run `terraform apply`. Home IPs change, so repeat this whenever SSH or the Jenkins UI times out. The GitHub webhook rule does not depend on your IP.

**Step 4: provision**
```bash
cd terraform
terraform init
terraform plan -out=tfplan
terraform apply tfplan
```
Takes about 15 minutes (EKS control plane is the slowest part).

**Step 5: operator access (per student session role)**
The `laptop` access entry in `main.tf` uses the role `arn:aws:iam::<account>:role/voclabs`, built from `aws_caller_identity`, so it works in any Learner Lab account. Without it, your `kubectl` returns "must be logged in".

**Step 6: Jenkins (after apply, wait 3 to 5 minutes for user-data)**
```bash
ssh -i shopops-jenkins.pem ec2-user@<jenkins_ip>
sudo cat /var/lib/jenkins/secrets/initialAdminPassword
```
Open `http://<jenkins_ip>:8080`, unlock, install suggested plugins, create an admin user.
Manual settings that are not in Terraform:
- Manage Jenkins > Nodes > Built-In Node: set executors to at least 1 and bring it online. Lower the temp-space threshold if it is flagged.
- New Item > `shopops` > Pipeline > Pipeline script from SCM > Git, your fork URL, branch `*/main`, script path `Jenkinsfile`.

**Step 7: application**
```bash
aws eks update-kubeconfig --name eks-shopops --region us-east-1
kubectl create namespace retail
kubectl apply -n retail -f kubernetes.yaml
```
Then click **Build Now** in Jenkins. The pipeline builds `retail-ui:<build>`, scans it, pushes to ECR and rolls out `ui`.

**Step 8: monitoring**
```bash
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm repo update
helm install monitoring prometheus-community/kube-prometheus-stack --version 94.2.2 -n monitoring --create-namespace -f monitoring-values.yaml
```

Fallback, if the chart cannot be fetched from the repo (for example on a network that blocks GitHub downloads):
```bash
helm pull prometheus-community/kube-prometheus-stack --version 94.2.2 --destination .
helm install monitoring ./kube-prometheus-stack-94.2.2.tgz -n monitoring --create-namespace -f monitoring-values.yaml
```
Grafana is reachable through a temporary LoadBalancer patch (see limitations). Revert it to `ClusterIP` afterwards.

**Step 9: serverless chain**
The incident bucket is created with the CLI (see limitation L5):
```bash
aws s3api create-bucket --bucket shopops-incidents-<your-name>-<year> --region us-east-1
```
Update `INCIDENTS_BUCKET` in `serverless.tf` to match. Test by forcing the alarm:
```bash
aws cloudwatch set-alarm-state --alarm-name shopops-node-cpu-high --state-value ALARM --state-reason "Manual test"
```

**Step 10: teardown (every session, to stop charges)**
```bash
kubectl delete -n retail -f kubernetes.yaml
kubectl delete namespace retail
kubectl delete namespace monitoring
cd terraform && terraform destroy -auto-approve
aws s3 rm s3://<incident-bucket> --recursive && aws s3api delete-bucket --bucket <incident-bucket>
```
Check with `aws eks list-clusters`, `aws ec2 describe-instances` and `aws elbv2 describe-load-balancers` that nothing remains. The state bucket and lock table are kept on purpose.

## 5. Learner Lab deviations and limitations

These are deliberate or forced changes from the project specification. Each is also discussed in the post-mortem.

| ID | Spec requirement | What was done | Reason |
|---|---|---|---|
| L1 | Persistent EBS gp3 volumes for Prometheus and Grafana | emptyDir storage (no persistence) | The EBS CSI add-on stayed in CREATING and its controller crash-looped: pods have no IRSA/Pod Identity credentials in the lab. Removed from Terraform. |
| L2 | GitHub webhook triggers the pipeline | Webhook on port 8080 allowed from GitHub's published hook ranges (read from `api.github.com/meta` by Terraform) | Security groups cannot filter by URL path, so GitHub's ranges reach the Jenkins listener, which stays behind Jenkins login. Build Now still works as a fallback. |
| L3 | Node authorisation via `aws-auth` / IAM | `LabRole` and the operator role get `AmazonEKSClusterAdminPolicy` through access entries | Learner Lab roles cannot be given narrower custom RBAC. Least-privilege namespace-scoped roles are the production target. |
| L4 | Trivy blocks vulnerable images | `--exit-code 0` (report only) | The application JAR has 6 open HIGH/CRITICAL findings in Jackson and Spring WebFlux; blocking would stop all releases until dependencies are upgraded. |
| L5 | Terraform manages all resources | Incident bucket created with the CLI | The lab Service Control Policy denies `s3:GetBucketObjectLockConfiguration`, which the Terraform S3 resource calls. |
| L6 | Cart service uses the real DynamoDB table | Cart uses the in-cluster DynamoDB emulator from the upstream "minimal" manifest | Pods cannot obtain AWS credentials for DynamoDB in the lab. The `shopops-carts` table exists but is unused by the app. |
| L7 | Databases and queues | MySQL, PostgreSQL, RabbitMQ, Redis run in-cluster | "Minimal" mode in the upstream manifest, to save RDS and ElastiCache cost. |
| L8 | Jenkins runs on a t3.small | t3.medium | The Maven build stalled and was killed under 2 GB RAM. |
| L9 | Terraform bootstraps Jenkins fully | Jenkins admin user, executors, job definition and the `/tmp` workaround are manual | Jenkins configuration is not automated. Trivy cache paths are now in `user_data`. |
| L10 | Metrics API for HPA | HPA configured (min 2, max 5, CPU 50%) but not verified | metrics-server could not reach kubelets on port 10250 (`tls: internal error`). Kubelet serving CSRs were approved manually but the handshake still failed. Also blocked `kubectl logs`. |
| L11 | Load test drives HPA scale-up | Skipped | Depends on L10. |
| L12 | Images from the ECR build | Rollout test used upstream public image tags | `retail-ui` was emptied by the stack teardown, so no image was available in ECR. The build path was verified in Step 4. |
| L13 | Module-based Helm install | Normal repo install; local tarball kept as fallback | GitHub release downloads timed out on one home network. Not a project requirement; the repo install works on other networks. |
| L14 | Access to Jenkins from anywhere | SSH and the Jenkins UI are limited to the operator's IP, set in `my_ip_cidr` | Home IPs change, so this is updated by hand and re-applied. Session Manager was tested but not used, since the setup was simpler with IP rules. |

## 6. Security notes

- No AWS keys are committed. Credentials come from the Learner Lab session only.
- `*.pem`, `*.tfstate`, `tfplan` and `*.tgz` are ignored in `.gitignore`.
- Jenkins SSH (22) and the UI (8080) are open to the operator's IP only. Port 8080 also accepts GitHub's webhook ranges, and Jenkins login still protects the UI.
- Grafana was exposed publicly only while a LoadBalancer was patched in, and was reverted afterwards.
- The Grafana admin password in `monitoring-values.yaml` is a lab placeholder. Rotate it before any real use.

## 7. Cost

The Learner Lab budget ($50) was tracked with the credit meter. The main costs per hour are the EKS control plane, the two t3.medium nodes and the Jenkins instance. Every session ends with `terraform destroy`.

## 8. Known gaps (summary)

- No working autoscaling demonstration (L10, L11).
- Trivy does not block (L4).
- Storage is ephemeral (L1).
- Cart does not use the real DynamoDB table (L6).