data "aws_region" "current" {}
data "aws_caller_identity" "current" {}

locals {
  name = "eggdrop"

  log_group_name = "/eggdrop/irc"

  # Minimum time between a bot's jumps to its slot server; the OnSlotServer
  # alarm window is derived from it.
  slot_gate_seconds = 1800

  # Listed nicks expected together; the group-size alarm fires below it.
  group_size = min(var.bots, length(var.nicks))

  # Terraform-triggered and updater-forced refreshes share these. Not shared:
  # skip_matching, which only the Terraform-triggered refresh sets (the updater
  # refreshes because instances must be replaced, so it skips nothing), and
  # alarm names, which the updater uses to hold itself back while the site is
  # down instead of attaching them to the refresh, which the group never did.
  refresh_preferences = {
    min_healthy_percentage = 100
    max_healthy_percentage = 100 + ceil(100 / var.bots)
    instance_warmup        = 30
  }

  # Literal, not read from the ASG and hook: user_data embeds config_hash,
  # which hashes the boot files that name them.
  lifecycle_hook_name = "launching"

  # Burstable nano and micro types only: the bot needs megabytes, and any
  # larger family costs many times a nano. The ASG draws from every type in
  # every zone, each type with its architecture's image.
  instance_types = {
    x86_64 = ["t3a.nano", "t3.nano", "t3a.micro", "t3.micro"]
    arm64  = ["t4g.nano", "t4g.micro"]
  }
  architectures = toset(keys(local.instance_types))

  type_architectures = merge([
    for architecture, types in local.instance_types : {
      for type in types : type => architecture
    }
  ]...)

  channel_ops = flatten([
    for channel, settings in var.channels : [
      for handle in settings.ops : { channel = channel, handle = handle }
    ]
  ])

  channel_voices = flatten([
    for channel, settings in var.channels : [
      for handle in settings.voices : { channel = channel, handle = handle }
    ]
  ])

  # Address only: only bots run in these subnets, and a claimed nick never
  # matches the ident fixed at connect.
  peer_masks = [for cidr in var.subnet_ipv6_cidr_blocks : "*!*@${trimsuffix(cidr, "::/64")}:*"]

  boot_files = {
    "config/eggdrop.conf" = templatefile("${path.module}/files/eggdrop.conf.tftpl", {
      nicks               = var.nicks
      ident               = var.ident
      irc_servers         = var.irc_servers
      server_spread       = coalesce(var.server_spread, "auto")
      net_type            = var.net_type
      asg_name            = local.name
      log_group           = local.log_group_name
      slot_gate_seconds   = local.slot_gate_seconds
      lifecycle_hook_name = local.lifecycle_hook_name
    })
    "config/eggdrop-token"       = file("${path.module}/files/eggdrop-token.py")
    "config/eggdrop-probe"       = file("${path.module}/files/eggdrop-probe.py")
    "config/eggdrop-config-sync" = file("${path.module}/files/config-sync.sh")
    "config/eggdrop-ready"       = file("${path.module}/files/ready.sh")
    "config/eggdrop-slot"        = file("${path.module}/files/eggdrop-slot.sh")
  }

  # The roster: channels, users and owner. The running bot picks changes up
  # through config-sync, so they stay out of config_hash.
  roster_files = {
    "config/eggdrop.tcl" = templatefile("${path.module}/files/eggdrop.tcl.tftpl", {
      region           = data.aws_region.current.region
      metric_namespace = var.metric_namespace
      domain_name      = var.domain_name
      channels         = var.channels
      channel_ops      = local.channel_ops
      channel_voices   = local.channel_voices
      users            = var.users
      peer_masks       = local.peer_masks
      owner            = var.owner
      group_size       = local.group_size
    })
  }

  config_files = merge(local.boot_files, local.roster_files)

  # Part of user_data, so a change to a boot file, or a new status key, is a
  # launch template change and the ASG replaces the instance. The instance
  # reads the key once at boot; a stale key would mint tokens the Lambda rejects.
  config_hash = sha256(join("", concat([for key in sort(keys(local.boot_files)) : local.boot_files[key]], [var.status_key])))
}
