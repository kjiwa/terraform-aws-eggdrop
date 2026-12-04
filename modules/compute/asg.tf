resource "aws_autoscaling_group" "this" {
  name = local.name

  # The instance role's policy must be current before the first launch;
  # Terraform infers no ordering from the launch template to the policy.
  depends_on = [aws_iam_role_policy.instance, aws_s3_object.config, aws_s3_object.status_key]

  min_size            = var.active ? var.bots : 0
  max_size            = var.active ? var.bots + 1 : 0
  desired_capacity    = var.active ? var.bots : 0
  vpc_zone_identifier = var.subnet_ids
  capacity_rebalance  = true

  mixed_instances_policy {
    launch_template {
      # The base specification is required; every override names its own.
      launch_template_specification {
        launch_template_id = aws_launch_template.this["x86_64"].id
        version            = aws_launch_template.this["x86_64"].latest_version
      }

      dynamic "override" {
        for_each = local.type_architectures
        content {
          instance_type = override.key

          launch_template_specification {
            launch_template_id = aws_launch_template.this[override.value].id
            version            = aws_launch_template.this[override.value].latest_version
          }
        }
      }
    }

    instances_distribution {
      spot_allocation_strategy                 = "price-capacity-optimized"
      on_demand_base_capacity                  = 0
      on_demand_percentage_above_base_capacity = var.spot_enabled ? 0 : 100
    }
  }

  tag {
    key                 = "Name"
    value               = local.name
    propagate_at_launch = true
  }

  tag {
    key                 = "Project"
    value               = local.name
    propagate_at_launch = true
  }

  instance_refresh {
    strategy = "Rolling"
    preferences {
      min_healthy_percentage = local.refresh_preferences.min_healthy_percentage
      max_healthy_percentage = local.refresh_preferences.max_healthy_percentage
      skip_matching          = true
      instance_warmup        = local.refresh_preferences.instance_warmup
    }
  }
}

# A separate resource, not initial_lifecycle_hook, which the provider applies
# only when the ASG is created and so would never reach the existing group. On
# a first create the first instances can launch before the hook exists.
resource "aws_autoscaling_lifecycle_hook" "launching" {
  name                   = local.lifecycle_hook_name
  autoscaling_group_name = aws_autoscaling_group.this.name
  lifecycle_transition   = "autoscaling:EC2_INSTANCE_LAUNCHING"
  heartbeat_timeout      = 3600
  default_result         = "ABANDON"
}

# Nothing completes it: hold Terminating:Wait so the bot stays online until EC2 reclaims it.
resource "aws_autoscaling_lifecycle_hook" "terminating" {
  name                   = "terminating"
  autoscaling_group_name = aws_autoscaling_group.this.name
  lifecycle_transition   = "autoscaling:EC2_INSTANCE_TERMINATING"
  heartbeat_timeout      = 120
  default_result         = "CONTINUE"
}
