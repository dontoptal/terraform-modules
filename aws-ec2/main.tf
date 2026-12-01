locals {
  published_ports = concat(
    var.published_ports,
    (var.access_key != null) ? [ 22 ] : []
  )

  # Fill in omitted source lists so every rule has a uniform shape.
  ingress_rules = {
    for port, rule in var.ingress_rules : port => merge({
      cidr_blocks      = []
      ipv6_cidr_blocks = []
      security_groups  = []
      prefix_list_ids  = []
      description      = null
    }, rule)
  }

  # A rule with an explicit port key opens that port even when it is not in published_ports.
  ingress_ports = distinct(concat(
    local.published_ports,
    [for port in keys(local.ingress_rules) : tonumber(port) if port != "*"],
  ))

  ingress_rules_by_port_candidates = {
    for port in local.ingress_ports : tostring(port) => try(
      local.ingress_rules[tostring(port)],
      lookup(local.ingress_rules, "*", null),
    )
  }

  ingress_rules_by_port = {
    for port, rule in local.ingress_rules_by_port_candidates : port => rule
    if rule != null
  }

  # Map of Amazon Linux 2023 AMI IDs per region
  ami_ids = {
    "eu-west-1" = "ami-09c20105c9b62f893"
    "us-east-1" = "ami-0f3caa1cf4417e51b"
  }

  # Extract role name from ARN if provided (for instance profile)
  iam_role_name_from_arn = var.iam_role_arn != null ? (
    length(regexall("([^/:]+)$", var.iam_role_arn)) > 0 ? regex("([^/:]+)$", var.iam_role_arn)[0] : var.iam_role_arn
  ) : null

  cloudwatch_agent_config = jsonencode(merge(
    {
      logs = {
        logs_collected = {
          files = {
            collect_list = [
              {
                file_path         = "/var/log/*.log"
                log_group_name    = var.aws_log_group
                log_stream_name   = "tf-aws-ec2"
                retention_in_days = var.aws_log_retention_days
              }
            ]
          }
        }
      }
    },
    var.cloudwatch_metrics_enabled ? {
      metrics = {
        namespace = var.cloudwatch_metrics_namespace
        append_dimensions = {
          InstanceId = "$${aws:InstanceId}"
        }
        metrics_collected = {
          mem = {
            measurement                 = ["mem_used_percent"]
            metrics_collection_interval = var.cloudwatch_metrics_interval
          }
          disk = {
            measurement                 = ["used_percent"]
            resources                   = ["*"]
            metrics_collection_interval = var.cloudwatch_metrics_interval
          }
        }
      }
    } : {}
  ))
}

# Security group allowing SSH + Published Ports
resource "aws_security_group" "ec2_sg" {
  name   = "${var.prefix}${var.name}${var.suffix}"
  vpc_id = var.vpc_id

  dynamic "ingress" {
    for_each = local.ingress_rules_by_port
    content {
      from_port        = tonumber(ingress.key)
      to_port          = tonumber(ingress.key)
      protocol         = "tcp"
      cidr_blocks      = ingress.value.cidr_blocks
      ipv6_cidr_blocks = ingress.value.ipv6_cidr_blocks
      security_groups  = ingress.value.security_groups
      prefix_list_ids  = ingress.value.prefix_list_ids
      description      = ingress.value.description
    }
  }

  egress {
    from_port        = 0
    to_port          = 0
    protocol         = "-1"
    cidr_blocks      = ["0.0.0.0/0"]
    ipv6_cidr_blocks = var.ipv6_enabled ? ["::/0"] : []
  }
}

# IAM role for EC2 if you want CloudWatch Logs later
resource "aws_iam_role" "ec2_role" {
  count = var.iam_role_arn != null ? 0 : 1
  name = "${var.prefix}${var.name}-ec2-role${var.suffix}"

  permissions_boundary = var.permissions_boundary
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = {
          Service = "ec2.amazonaws.com"
        }
        Action = "sts:AssumeRole"
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "ec2_cloudwatch" {
  count = var.iam_role_arn != null ? 0 : 1
  role       = aws_iam_role.ec2_role[0].name
  policy_arn = "arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy"
}

resource "aws_iam_instance_profile" "ec2_profile" {
  name = "${var.prefix}${var.name}${var.suffix}"
  role = var.iam_role_arn != null ? local.iam_role_name_from_arn : aws_iam_role.ec2_role[0].name
}

# EC2 instance
resource "aws_instance" "instance" {
  ami           = var.ami_id != null ? var.ami_id : local.ami_ids[var.aws_region]
  instance_type = var.instance_type
  subnet_id     = var.subnet_ids[0]
  vpc_security_group_ids = [aws_security_group.ec2_sg.id]
  iam_instance_profile = aws_iam_instance_profile.ec2_profile.name
  key_name      = var.access_key
  ipv6_address_count     = var.ipv6_enabled ? 1 : 0

  user_data_replace_on_change = true
  user_data = local.setup_ec2_for_docker_compose_script

  # Tags are set here, rather than with a separate aws_ec2_tag, because aws_instance
  # manages root_block_device.tags and would otherwise strip externally added tags.
  root_block_device {
    volume_size = var.root_volume_size
    tags = {
      Name = "${var.prefix}${var.name}-root${var.suffix}"
    }
  }

  tags = merge(
    var.tags,
    {
      Name = "${var.prefix}${var.name}${var.suffix}",
      ManagedBy = "terraform"
      TfModule = "donuk:Terraform-Modules/aws-ec2"
    }
  )
}

# Attach EBS volumes if provided
resource "aws_volume_attachment" "volume_attach" {
  for_each = var.volumes
  
  device_name = each.value.device_name
  volume_id   = each.value.id
  instance_id = aws_instance.instance.id
  
  # Prevent volume from being detached when instance is stopped
  skip_destroy = true
}
locals {
  # The AWS provider resizes root volumes in place. Including the size in user_data
  # makes any change to it force instance replacement (via user_data_replace_on_change),
  # so cloud-init can grow the partition and filesystem on first boot.
  setup_ec2_for_docker_compose_script = <<EOF
#!/bin/bash

# root_volume_size: ${var.root_volume_size}

BOOT_SCRIPT=/var/lib/cloud/scripts/per-boot/run-services.sh

export AWS_REGION="${var.aws_region}"
export AWS_LOG_GROUP="${var.aws_log_group}"
export EC2_HOSTNAME="${var.prefix}${var.name}${var.suffix}"
export LOG_FILE="/var/log/install.log"

main() {
  setup | tee $LOG_FILE
  run_boot_script "$BOOT_SCRIPT"
}

setup() {
  ${var.cloudwatch_agent_enabled ? "install_cloudwatch_logging" : "dnf install -y jq"}
  install_requirements
  install_boot_script "$BOOT_SCRIPT"
}

install_requirements() {
  noop
  mount_volume
  ${var.install_script}
}

mount_volume() {
  ${length(var.volumes) > 0 ? join("\n", [
    for mount_point, vol in var.volumes :
    <<MOUNT
# Wait for volume to be attached: ${vol.id}
DEVICE="${vol.device_name}"
MOUNT_POINT="${mount_point}"
MAX_WAIT=60
WAITED=0

# Modern kernels may rename /dev/sdf to /dev/xvdf
if [ ! -e "$DEVICE" ]; then
  ALT_DEVICE="$${DEVICE/sd/xvd}"
  if [ -e "$ALT_DEVICE" ]; then
    DEVICE="$ALT_DEVICE"
  fi
fi

while [ ! -e "$DEVICE" ] && [ $WAITED -lt $MAX_WAIT ]; do
  echo "Waiting for volume to attach at $DEVICE..."
  sleep 2
  WAITED=$((WAITED + 2))
done

if [ ! -e "$DEVICE" ]; then
  echo "ERROR: Volume device $DEVICE not found after $${MAX_WAIT}s"
  exit 1
fi

# Create mount point
mkdir -p "$MOUNT_POINT"

# Check if volume has a filesystem
if ! blkid "$DEVICE"; then
  ${vol.format ? <<FORMAT
  echo "Volume $DEVICE has no filesystem. Creating ext4 filesystem..."
  mkfs -t ext4 "$DEVICE"
FORMAT
: <<NOFORMAT
  echo "ERROR: Volume $DEVICE has no filesystem. Please format the volume before attaching."
  echo "You can format it with: mkfs -t ext4 $DEVICE"
  echo "Or set format=true in the volume configuration to auto-format."
  exit 1
NOFORMAT
}
fi

# Mount the volume
mount "$DEVICE" "$MOUNT_POINT"

# Add to fstab for persistence across reboots
if ! grep -q "$DEVICE" /etc/fstab; then
  UUID=$(blkid -s UUID -o value "$DEVICE")
  echo "UUID=$UUID $MOUNT_POINT ext4 defaults,nofail 0 2" >> /etc/fstab
fi

echo "Volume mounted at $MOUNT_POINT"
MOUNT
  ]) : "noop"}
}

install_cloudwatch_logging() {
  # Install CloudWatch Logs agent
  dnf install -y amazon-cloudwatch-agent jq

  # Configure awslogs to use the correct region and log group
  sed -i "s/region = .*/region = ${var.aws_region}/" /etc/awslogs/awscli.conf
  sudo mkdir -p /etc/awslogs/config/
  cat > /opt/aws/amazon-cloudwatch-agent/etc/amazon-cloudwatch-agent.json <<'EOL'
${local.cloudwatch_agent_config}
EOL

  /opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl \
  -a fetch-config \
  -m ec2 \
  -c file:/opt/aws/amazon-cloudwatch-agent/etc/amazon-cloudwatch-agent.json \
  -s

  systemctl enable amazon-cloudwatch-agent

}

install_boot_script() {
  SCRIPT="$1"

  (cat <<'BASH'
  #!/bin/bash -x

  PATH=$PATH:/usr/local/bin/
  export AWS_REGION="${var.aws_region}"
  export AWS_LOG_GROUP="${var.aws_log_group}"
  export EC2_HOSTNAME="${var.prefix}${var.name}${var.suffix}"
  export LOG_FILE="/var/log/run.log"

  main() {
    cd /home/ec2-user/

    while true; do 
      generate_env_file > .env
      maintenance
      sleep ${var.sync_period}
    done
  }

  maintenance() {
    noop
    ${var.maintenance_script}
  }

  get_secret_as_env() {
    SECRET_ID="$1"
    PREFIX="$2"
    SECRET_JSON="$(aws secretsmanager get-secret-value --region ${var.aws_region} --secret-id "$SECRET_ID" --query 'SecretString' --output text)"
    echo "$SECRET_JSON" | jq -r --arg prefix "$PREFIX" '
      to_entries[]
      | "\($prefix)_\(.key
          | ascii_upcase
          | gsub("[^A-Z0-9]"; "_")
        )=\(.value | @sh)"
    '
  }

  noop() {
    true
  }

  generate_env_file() {
    get_env_from_secrets
    get_env_from_variable
    get_env_from_ec2_config
  }

  get_env_from_ec2_config() {
    cat <<ENV
AWS_REGION="${var.aws_region}"
AWS_LOG_GROUP="${var.aws_log_group}"
EC2_HOSTNAME="${var.prefix}${var.name}${var.suffix}"
ENV
  }

  get_env_from_variable() {
    cat <<ENV
${join("\n", [
  for key, value in var.environment:
  "${key}=\"${value}\""
])}
ENV
  }


  get_env_from_secrets() {
    noop

    ${join("\n", [
      for prefix, secret_id in var.secrets:
      "get_secret_as_env ${secret_id} ${prefix}"
    ])}
  }

  main | tee > $LOG_FILE 2>&1
BASH
) | sed 's/^  //' > "$SCRIPT"

  chmod +x "$SCRIPT"
}

run_boot_script() {
  SCRIPT="$1"
  "$SCRIPT"
}

noop() {
  true
}

main
  EOF
}
