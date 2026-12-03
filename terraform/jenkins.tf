# Latest Amazon Linux 2023 AMI, resolved from AWS's public SSM parameter
data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

# Learner Lab's pre-made instance profile wrapping LabRole
data "aws_iam_instance_profile" "lab" {
  name = "LabInstanceProfile"
}

# Your current public IP. Update this and run terraform apply when SSH or the Jenkins UI stops responding.
locals {
  my_ip_cidr = "105.106.103.23/32"
}

# GitHub's published webhook source ranges (IPv4 only), read at plan time so they stay current.
# Requires the "http" provider in the terraform block (backend.tf).
data "http" "github_meta" {
  url = "https://api.github.com/meta"
  request_headers = {
    Accept     = "application/vnd.github+json"
    User-Agent = "shopops-terraform"
  }
}

locals {
  github_hook_cidrs = [
    for c in jsondecode(data.http.github_meta.response_body).hooks : c
    if !strcontains(c, ":")
  ]
}

resource "aws_security_group" "jenkins" {
  name        = "shopops-jenkins-sg"
  description = "Jenkins: no SSH or UI from the internet; webhook from GitHub only"
  vpc_id      = aws_vpc.main.id

  ingress {
    description = "SSH from my IP"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = [local.my_ip_cidr]
  }

  ingress {
    description = "Jenkins UI from my IP"
    from_port   = 8080
    to_port     = 8080
    protocol    = "tcp"
    cidr_blocks = [local.my_ip_cidr]
  }

  # GitHub webhook deliveries to /github-webhook/ on port 8080.
  # Security groups cannot filter by URL path, so GitHub's ranges can reach the Jenkins listener on 8080
  # (still behind Jenkins login).
  ingress {
    description = "Jenkins webhook from GitHub"
    from_port   = 8080
    to_port     = 8080
    protocol    = "tcp"
    cidr_blocks = local.github_hook_cidrs
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "shopops-jenkins-sg" }
}

resource "aws_instance" "jenkins" {
  ami                    = data.aws_ssm_parameter.al2023.value
  instance_type          = "t3.medium"
  subnet_id              = aws_subnet.public[0].id
  vpc_security_group_ids = [aws_security_group.jenkins.id]
  key_name               = "shopops-jenkins"
  iam_instance_profile   = data.aws_iam_instance_profile.lab.name

  root_block_device {
    volume_size = 20
    volume_type = "gp3"
  }

    user_data = <<-EOF
    #!/bin/bash
    set -eux
    fallocate -l 2G /swapfile && chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile
    echo '/swapfile swap swap defaults 0 0' >> /etc/fstab
    dnf update -y
    dnf install -y docker java-21-amazon-corretto-headless git
    systemctl enable --now docker
    usermod -aG docker ec2-user

    # Jenkins (requires Java 21 or 25)
    wget -O /etc/yum.repos.d/jenkins.repo https://pkg.jenkins.io/redhat-stable/jenkins.repo
    rpm --import https://pkg.jenkins.io/redhat-stable/jenkins.io-2023.key
    dnf install -y jenkins
    alternatives --set java /usr/lib/jvm/java-21-amazon-corretto.x86_64/bin/java
    usermod -aG docker jenkins

    # Trivy cache paths (Learner Lab: /tmp is too small for the Java DB)
    mkdir -p /var/lib/jenkins/trivy-tmp /var/lib/jenkins/trivy-cache
    chown -R jenkins:jenkins /var/lib/jenkins/trivy-tmp /var/lib/jenkins/trivy-cache

    systemctl enable --now jenkins

    # kubectl (matches EKS 1.35)
    curl -sLo /usr/local/bin/kubectl "https://dl.k8s.io/release/v1.35.0/bin/linux/amd64/kubectl"
    chmod +x /usr/local/bin/kubectl

    # Trivy
    curl -sfL https://raw.githubusercontent.com/aquasecurity/trivy/main/contrib/install.sh | sh -s -- -b /usr/local/bin
  EOF

  tags = { Name = "shopops-jenkins" }
}

output "jenkins_url" {
  value = "http://${aws_instance.jenkins.public_ip}:8080"
}

output "jenkins_ssh" {
  value = "ssh -i shopops-jenkins.pem ec2-user@${aws_instance.jenkins.public_ip}"
}