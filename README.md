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
Then set `bucket` in `terraform/backend.tf` to your bucket name. Create the `$10` budget in the console.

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

The first apply can fail with `Period must not be null` on `aws_cloudwatch_metric_alarm.node_cpu_high`. This is expected: the alarm is planned before the worker nodes exist, so the `aws_instances` lookup finds no nodes. Check that the nodes are running:
```bash
aws ec2 describe-instances --filters "Name=tag:eks:cluster-name,Values=eks-shopops" "Name=instance-state-name,Values=running" --query "Reservations[].Instances[].InstanceId" --output text
```
When two instance IDs print, run `terraform apply` again. Terraform creates only the missing alarm. Confirm with `aws cloudwatch describe-alarms --alarm-names shopops-node-cpu-high --query "MetricAlarms[0].Metrics[].Id" --output text`, which should list `n0`, `n1` and `avg_cpu`.

**Step 5: operator access (per student session role)**
The `laptop` access entry in `main.tf` uses the role `arn:aws:iam::<account>:role/voclabs`, built from `aws_caller_identity`, so it works in any Learner Lab account. Without it, your `kubectl` returns "must be logged in".

**Step 6: Jenkins (after apply, wait 3 to 5 minutes for user-data)**
```bash
ssh -i shopops-jenkins.pem ec2-user@<jenkins_ip>
sudo cat /var/lib/jenkins/secrets/initialAdminPassword
```
Open `http://<jenkins_ip>:8080`, unlock, install suggested plugins, create an admin user.
Manual settings that are not in Terraform:
- New Item > `shopops` > Pipeline > Under Triggers, check "GitHub hook trigger for GITScm polling" > Pipeline script from SCM > Git, your fork URL, branch `*/main`, script path `Jenkinsfile`.

Note: any pipeline build you run will fail before running step 7, because the `retail` namespace does not exist yet. The build stage will succeed, but the deploy stage will fail with `namespace "retail" not found`. Step 7 creates the namespace and deploys the app.

**Step 6b: GitHub webhook (optional, so pushes start builds automatically)**
Terraform already allows GitHub's webhook ranges on port 8080. Then:
1. In the repo, go to Settings > Webhooks > Add webhook.
2. Payload URL: `http://<jenkins_ip>:8080/github-webhook/` (keep the trailing slash).
3. Content type: `application/json`. Secret: leave empty.
4. Events: "Just the push event". Active: checked. Save.
5. Open the webhook, then Recent Deliveries. A green response code means Jenkins received it.
6. In the Jenkins job, Build Triggers: make sure "GitHub hook trigger for GITScm polling" is selected.
7. Push a small commit. A build should start without Build Now.

If the delivery times out, check that the Jenkins security group has port 8080 open to GitHub's ranges and that `<jenkins_ip>` is the current instance IP. If it returns 404, check the `/github-webhook/` path and that the GitHub plugin is installed.

**Step 7: application**
go to the root of the repo (`/shopops`) and run:
```bash
aws eks update-kubeconfig --name eks-shopops --region us-east-1
kubectl create namespace retail
kubectl apply -n retail -f kubernetes.yaml
kubectl wait --for=condition=available deployment/ui -n retail --timeout=300s
```
Open the storefront once the `ui` pods are ready:
```bash
kubectl get svc ui -n retail
```
Copy the `EXTERNAL-IP` (a long AWS hostname, wait a minute or two if it shows `<pending>`) and open `http://<EXTERNAL-IP>` in a browser. You should see the store homepage. Add a product to the cart to check that the app responds.

Run this once before the first pipeline build. The deploy stage fails with `namespace "retail" not found` if the namespace does not exist yet, because the pipeline only updates the `ui` image, it does not create the app.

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
**Open Grafana** (port-forward fails in this lab because it goes through the kubelet, so use a temporary LoadBalancer):
```bash
# 1. Get the admin password
kubectl --namespace monitoring get secrets monitoring-grafana -o jsonpath="{.data.admin-password}" | base64 -d ; echo

# 2. Expose Grafana (wait 1 to 3 minutes for EXTERNAL-IP, then press Ctrl+C)
kubectl patch svc monitoring-grafana -n monitoring -p '{"spec":{"type":"LoadBalancer"}}'
kubectl get svc monitoring-grafana -n monitoring -w
```
Open `http://<EXTERNAL-IP>` in a browser and log in as `admin` with the password from step 1. Check the alert under Alerting > Alert rules (`KubePodCrashLooping`). It shows `Normal` until a pod crash-loops, so trigger it with a pod that exits on purpose:
```bash
kubectl run crashloop-test -n retail --image=busybox:1.36 --restart=Always -- sh -c "exit 1"
kubectl get pod crashloop-test -n retail -w
```
Wait until `RESTARTS` climbs a few times (back-off slows restarts, so this can take a few minutes), then wait about 15 minutes. The alert goes Pending, then Firing. Delete the test pod afterwards:
```bash
kubectl delete pod crashloop-test -n retail
```

When you're done, switch it back to `ClusterIP`:
```bash
kubectl patch svc monitoring-grafana -n monitoring -p '{"spec":{"type":"ClusterIP"}}'
```

**Step 9: serverless chain**
The incident bucket is created with the CLI (see limitation L5):
```bash
aws s3api create-bucket --bucket shopops-incidents-<your-name>-<year> --region us-east-1
```
Update `INCIDENTS_BUCKET` in `serverless.tf` to match. Test by forcing the alarm:
```bash
aws cloudwatch set-alarm-state --alarm-name shopops-node-cpu-high --state-value ALARM --state-reason "Manual test"
```

**Verify the chain** (CloudWatch alarm > SNS > Lambda > DynamoDB and S3):
```bash
# 1. Alarm history: the forced ALARM state should be listed
aws cloudwatch describe-alarm-history --alarm-name shopops-node-cpu-high --history-item-type StateUpdate --max-records 3 --query "AlarmHistoryItems[].[Timestamp,HistorySummary]" --output table

# 2. Lambda logs: an invocation from the last 15 minutes (MSYS_NO_PATHCONV stops Git Bash rewriting the path)
MSYS_NO_PATHCONV=1 aws logs tail /aws/lambda/shopops-incident-handler --since 15m

# 3. DynamoDB: one row with state ALARM
aws dynamodb scan --table-name shopops-incidents --query "Items[].[id.S,state.S,alarm.S]" --output table

# 4. S3: one JSON report per invocation
aws s3 ls s3://shopops-incidents-<your-name>-<year>/incidents/
```
Expect one invocation, one DynamoDB row and one S3 report, all for the forced `ALARM`. The alarm also returns to `OK` on its own, but the Terraform only notifies SNS on `alarm_actions`, so the return to `OK` does not invoke the Lambda. If the Lambda log shows an error, fix that before looking at the tables.

**Step 9b: autoscaling and rolling update / rollback (Step 7 of the brief)**
Configure the HPA (2 to 5 replicas, 50% CPU) on `ui`:
```bash
# Create an HPA for the ui deployment: keep 2 to 5 pods, add pods when average CPU passes 50%
kubectl autoscale deployment ui -n retail --min 2 --max 5 --cpu-percent 50
# Show the HPA: current CPU vs target, min/max pods, current replica count
kubectl get hpa ui -n retail
# Show the HPA's conditions and events, including why it cannot read CPU
kubectl describe hpa ui -n retail
```
`TARGETS` should show a CPU percentage. In this lab it stays `<unknown>` because metrics-server cannot reach the kubelets (limitation L10), so the HPA is configured but its scaling is not verified. The load test is skipped for the same reason (L11).

Rolling update, then rollback. Use the public upstream image tag for the update, then undo back to the pipeline image:
```bash
# Switch the ui container to the upstream 1.6.2 image (creates a new revision, replaces pods gradually)
kubectl set image deployment/ui ui=public.ecr.aws/aws-containers/retail-store-sample-ui:1.6.2 -n retail
# Wait until the new pods are ready
kubectl rollout status deployment/ui -n retail
# List the revisions kept for this deployment
kubectl rollout history deployment/ui -n retail
# Go back to the previous revision (the pipeline image)
kubectl rollout undo deployment/ui -n retail
kubectl rollout status deployment/ui -n retail
kubectl get deployment ui -n retail -o jsonpath="{.spec.template.spec.containers[0].image}"; echo
```
The last command should print the ECR image from the pipeline again, which shows the rollback worked. Open the storefront after each step to confirm the app still responds.

**Step 10: teardown (every session, to stop charges)**
Run the script from the repo root. It removes the Kubernetes resources, empties and deletes the incident bucket, runs `terraform destroy`, then lists anything still running:
```bash
bash scripts/cleanup.sh
```
Manual equivalent, if the script fails partway:
```bash
kubectl delete -n retail -f kubernetes.yaml
kubectl delete namespace retail
kubectl delete namespace monitoring
cd terraform && terraform destroy -auto-approve
aws s3 rm s3://<incident-bucket> --recursive && aws s3api delete-bucket --bucket <incident-bucket>
```
Check with `aws eks list-clusters`, `aws ec2 describe-instances` and `aws elbv2 describe-load-balancers` that nothing remains. The state bucket and lock table are kept on purpose.

## 4.1 Monitoring comparison: Prometheus vs CloudWatch

The project uses both. Each covers a different layer, so the comparison shows why.

| Aspect | Prometheus + Grafana (in cluster) | CloudWatch (AWS managed) |
|---|---|---|
| Source of data | Scrapes pod, container and node metrics (kube-state-metrics, node-exporter) | Hypervisor metrics for each EC2 instance (`AWS/EC2`, `CPUUtilization`) |
| Detail | Per pod, container and namespace, e.g. restart counts for `KubePodCrashLooping` | Per instance only; no pod or container view |
| Default resolution | Scrape interval set by the chart (about 30 s) | 5 minutes for EC2 basic monitoring |
| Alerting | PrometheusRule and Alertmanager | Alarm, which can publish to SNS and invoke Lambda directly |
| Retention | Set in `monitoring-values.yaml` (2 days here); emptyDir, so lost on pod restart | Up to 15 months, aggregated over time; managed by AWS |
| Cost | Runs on the cluster nodes, so it uses node CPU and memory | Billed per alarm and per metric, with no extra nodes |
| Used for | `KubePodCrashLooping` alert and the Grafana dashboard | Node CPU alarm that starts the incident chain (SNS, Lambda, DynamoDB, S3) |

In this project, CloudWatch sees the nodes from outside, and Prometheus sees the workloads from inside. The node CPU alarm cannot tell which pod is busy, and Prometheus cannot be the trigger for the managed Lambda chain without extra wiring. For a production setup, you would keep Prometheus for pod-level alerts and use CloudWatch for node-level and AWS service alerts.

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
| L15 | Liveness and readiness probes for the five services | Readiness probes are configured for all five services; liveness probes are not | The upstream manifest doesn't include liveness probes because the sample app's authors chose readiness-only. Readiness probes decide whether a pod receives traffic. Liveness probes restart a pod that stops responding. For a demo, readiness is enough to show the app is healthy, so they left liveness out. |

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
- No liveness probes; readiness probes only (L15).
- Trivy does not block (L4).
- Storage is ephemeral (L1).
- Cart does not use the real DynamoDB table (L6).