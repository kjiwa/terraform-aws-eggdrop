# terraform-aws-eggdrop

Terraform module for a stateless [Eggdrop](https://www.eggheads.org/) IRC bot on an AWS Spot instance, IPv6-only by default, with a status page.

The bot holds ops in your channels and ops the users you list when they join. It exists for networks without ChanServ, where a channel keeps its ops only while someone with ops stays in it: it runs several bots that op each other, so one that reconnects is opped by a peer that stayed. A client never re-ops a bot that rejoins an occupied channel.

Nothing persists. The instance rebuilds its userfile from the module's inputs on every boot, so there is no data volume and no backup. The first boot on an AMI compiles the pinned Eggdrop release from the bot bucket and caches the bundle under `builds/` for subsequent boots.

## What it builds

| Module | Resources |
| --- | --- |
| `modules/network` | IPv6-only VPC with a subnet in every availability zone, egress-only internet gateway, S3 gateway endpoint, EC2 Instance Connect Endpoint. No public IPv4 unless `ipv4_enabled`, and no inbound path except tcp/113 with `ident`. |
| `modules/compute` | Spot Auto Scaling group of `bots` instances across every zone and six burstable types (`t3a`, `t3` and `t4g` nano and micro, x86_64 and arm64), stock Amazon Linux 2023 patched by a daily AMI updater, the bot bucket, the rendered Eggdrop config, and a launch hook that holds each new bot in `Pending:Wait` until it is in its channels. |
| `modules/monitoring` | The [status page](https://github.com/kjiwa/terraform-aws-status-page) availability and alarm modules, with the canary off. |
| `modules/status` | The status page core plus a plugin that checks an HMAC token. |
| `modules/edge` | CloudFront and an ACM certificate at the apex of your domain. `/` redirects to `/status`. Every response carries HSTS, `nosniff`, a strict-origin referrer policy, `X-Frame-Options: SAMEORIGIN` and a `frame-ancestors 'self'` CSP. |

## Usage

```hcl
module "eggdrop" {
  source = "git::https://github.com/kjiwa/terraform-aws-eggdrop.git?ref=vX.Y.Z"
  providers = {
    aws           = aws
    aws.us_east_1 = aws.us_east_1
  }

  domain_name = "bot.example.com"
  zone_id     = aws_route53_zone.this.zone_id
  alert_email = "ops@example.com"

  irc_servers = [{ host = "irc.example.net" }]
  net_type    = "EFnet"
  channels    = { "#example" = { ops = ["alice"], voices = ["bob"] } }
  users       = { alice = ["*!*alice@2001:db8:1:2??:*"], bob = ["*!*bob@2001:db8:1:3??:*"] }
  owner       = "alice"

  eggdrop = { version = "1.10.2", sha256 = "<sha256 of eggdrop-1.10.2.tar.gz>" }
}
```

See `examples/minimal`. Pin a literal `?ref=vX.Y.Z`; before 1.0 a minor release may break.

| Input | Meaning |
| --- | --- |
| `domain_name`, `zone_id` | Apex domain for the status page and its Route 53 zone. |
| `alert_email` | Receives the DOWN and RECOVERED emails. |
| `irc_servers` | List of `{ host, port = 6697 }`: round-robin names or servers of one IRC network, 1 to 50 unique pairs. These are the seeds the bots [discover the network's servers](#server-discovery) from and the ports they probe, or with `server_spread = "static"` the servers themselves. TLS over IPv6, so the network needs servers with AAAA records unless `ipv4_enabled`. Egress opens once per distinct port. |
| `server_spread` | `topology`, `seeds` or `static`: how the bots [spread over the network's servers](#server-discovery). Default null, which uses `topology` where the network answers `LINKS` and `seeds` where it does not. |
| `net_type` | Eggdrop's `net-type` for the network of `irc_servers`: EFnet, IRCnet, Undernet, DALnet, Libera, freenode, QuakeNet, Rizon or Other. Each bot's ident and realname follow its claimed nick from its next connect. |
| `channels` | Channels to join, each with `ops` and `voices`: the handles in `users` the bot ops or voices there (a handle is in one list, not both). Optional `bitch` and `revenge` (both `false`) turn on [channel protection](#channel-protection). |
| `users` | Handle to hostmask patterns of the people the bot recognises. |
| `owner` | The handle in `users` that may request a status page link. It gets no ops unless a channel lists it. |
| `eggdrop` | `{ version, sha256 }` of the release to compile. |
| `nicks`, `bots` | Optional, `["eggdrop"]` and `1`. The names the bots take, and how many run. A bot boots as the nick of its [slot](#slot-assignment); one without a slot is a spare, which takes a listed nick once one is free, so a replacement fills the gap. `bots` is at least the number of nicks, and extra bots stay spares. Use two or more to keep ops through a reclaim. |
| `spot_enabled`, `active` | Optional: Spot or On-Demand (`true`), sleep switch (`true`). |
| `image_ids` | Optional, `null`. `{ arm64, x86_64 }` AMI IDs of an Amazon Linux 2023 release to pin. Null runs the AMI updater instead (see "Updating the image"). Changing a pin replaces the launch templates and so the bots. |
| `ami_max_age_days` | Optional, `14`. Age past which a running bot's AMI makes the updater replace the bots, when a newer AMI is targeted. |
| `ipv4_enabled` | Optional, `false`. Gives the instance a public IPv4 address, about 3.65 USD a month, and opens the IRC port over IPv4, for servers with no AAAA record. |
| `ident` | Optional, `false`. The bots answer RFC 1413 ident queries with Eggdrop's built-in server, so IRC servers show each nick as the username, without the `~`. tcp/113 is open to any IPv6 address, because the servers that will ask are discovered at run time; Eggdrop listens only while it connects and stops after one reply or the server's welcome. The IPv6 default route switches to an internet gateway; the security group stays the only inbound control. Changing it replaces the instances. |

### Masks

The bot's address changes with every replacement, but a client's does not leave its VPC's `/56`. Match the ident and the `/56` rather than a full address. For the `/56` `2001:db8:1:200::/56`, the fourth group runs `2??`:

```
*!*alice@2001:db8:1:2??:*
```

The module adds the handle `peers` for the bots' own address ranges (each subnet's `/64`), opped in every channel. `users` and `nicks` may not use that handle.

Ident proves nothing, so trust follows the host part: a mask is only as narrow as its host.

### Coming from eggdrop.conf

| Eggdrop | Here | Why |
| --- | --- | --- |
| `.+user`, `.+host` | `users` | Every handle is re-added on each roster load, so the roster is the whole userfile. |
| `chattr h \|+ao #c` | `ops` | Flags are per channel; no user holds a global flag. |
| `chattr h \|+gv #c` | `voices` | `g` voices on join and re-voices after a devoice by a non-master. |
| Owner | `owner` | `\|+fmao` in the channels that list it, never `+n`. |
| `channel add` | `channels` keys | Each channel is added, and its `chanmode` is set from `private` on every roster load. |
| `chanset +bitch`, `+revenge` | `bitch`, `revenge` | Booleans per channel, both `false` by default. |
| `chanmode +ntsi`, `+I`, `chanset +private` | `private` | Boolean per channel, `false` by default; see [Private channels](#private-channels). |
| `chanset +protectops` | Always on | A deopped listed op is re-opped. |
| `revenge-mode 3` | Fixed | Revenge deops, removes ops, kicks and bans. |
| `ban-time 120` | Fixed | Matches the lifetime of a revenge ban. |
| `chanmode +nt` | Fixed | Set on every channel that is not `private`. |
| `nick`, `altnick`, `username`, `realname` | `nicks` | A spare's nick is the first five characters of the first listed nick and the last four of the instance id, `altnick` is those five characters plus a digit, and username and realname follow the claimed nick. |
| `server add`, `net-type` | `irc_servers`, `net_type` | TLS only. |
| `aop-delay`, `flood-*`, `ban-type` | Unset | Left at Eggdrop's own defaults. |

Not supported: the partyline, DCC and telnet (the config has no `listen`), botnet `.+bot` and `.link`, userfile sharing, `/msg` commands other than `status` and `reset`, scripts, modules beyond those the config loads, halfop, and the `+k`, `+d` and `+q` flags.

## Operating

1. Apply. The instance waits for the Eggdrop tarball. One that is not ready 15 minutes after launch is replaced, and the replacement waits in turn. In an account that has never launched a Spot instance, the first launch fails with "Authentication Failure" while AWS creates its Spot service-linked role. Apply again: the failed Auto Scaling group is replaced.
2. Upload it. The script checks the hash before the bucket sees it, and the instance checks it again:

   ```sh
   scripts/upload.sh --version 1.10.2 --sha256 <hash> --bucket "$(terraform output -raw bucket_name)"
   ```

3. Op one bot once from a client that has ops. It ops the other, and from then on the bots op each other. A bot that rejoins a channel with no peer in it is not opped until someone ops it.
4. Message the bot `status` from a client whose hostmask matches `owner`. It replies with a link that signs you in for 1 hour. `reset` from the same client reloads the roster; see [Channel protection](#channel-protection).

To upgrade from v0.1.0, apply with `active = false` first, then apply the new version with `active = true`: the subnets are replaced, which cannot happen while an instance is running in the old one.

To roll out a new Eggdrop version, upload the new tarball, then change `eggdrop`. Changes to `channels`, `users` and `owner` do not replace the instance: the bot checks the bucket every minute and, when the roster differs, reloads in place without leaving IRC. A channel removed from `channels` is dropped from the bot's list but not necessarily parted. Any other change to the rendered config, to `nicks`, `irc_servers` or `image_ids`, or a new status key refreshes the instances one at a time: each new bot waits in `Pending:Wait` until it is in its channels, and the old one is retired after. The refresh needs a peer in place to op the new bot, so it keeps ops with two or more bots; `terraform output asg_name` names the group for a manual `aws autoscaling start-instance-refresh`.

The roster script (`config/eggdrop.tcl`) is applied to running bots in place, but the config reaches a bot only when its instance is replaced, so the two must stay compatible for one release: the script stubs every proc and variable it takes from the config (`eggdrop_on_slot_server`, `eggdrop_instance_id`, `eggdrop_json_string`, `eggdrop_probes_json`, `eggdrop_nicks`, `eggdrop_umode`, `eggdrop_deaf`).

### Channel protection

With `bitch` the bots deop anyone opped without being listed, unless a bot or the owner opped them. With `revenge` they punish whoever deops or kicks a listed op: deop, remove the handle's ops, kick, and ban for 120 minutes. A deopped listed op is re-opped either way.

The bots are masters and friends everywhere, and the owner in the channels that list it, so revenge spares them there and a bot never undoes the owner's ops or deops. The owner's trust follows its mask: anyone matching it is the owner. Other users hold only `+ao` or `+gv`. A voice that a non-master devoices is voiced again, and revenge does not cover voices.

A mask that matches a stranger can get a real user punished. Message `reset` to each bot from the owner: it reloads the roster, which restores ops, and lifts the bans in the bot's list. A roster change or an instance replacement does the same. Unlifted bans expire after 120 minutes.

The status page's Bots section shows each channel's enabled settings (`+protectops +bitch +revenge`, or `no channel protection`), read from the bot itself, so it confirms a roster change was loaded. To test the behaviour from a client: with a second client on a host that matches no roster mask, op it as the owner (the owner is a master, so `bitch` leaves it), then deop the owner from it. A bot re-ops the owner and deops, kicks and bans the second client (`*!*user@*.host`, 120 minutes). `reset` lifts the bans.

### Private channels

`private = true` on a channel makes it secret and invite-only (`chanmode +ntsi`): it is absent from `LIST` and from `WHOIS`, and a `JOIN` from anyone else is refused with 473. The bots keep the mode set while they are opped. Each bot sets an `I` invite for every mask of every handle that is an op or a voice there, the bots' own `peers` addresses included, and it removes any other invite on each roster load, so the roster is the whole list. The server must advertise `I` as a list mode in `CHANMODES`. If it does not, the channel is set `+s` only, with a line in the Eggdrop log, because invites that are never set would let nobody in; the expulsion below then keeps strangers out. The mode is re-applied when a new server's `CHANMODES` arrives. If a member is refused with 473 although their mask is listed, the owner messages each bot `reset`, which sets the invites again.

Anyone in a private channel who is not an op, a voice or a bot is banned by ident and host (`*!ident@host`, for the channel's 120 minutes) and kicked, on join and again each minute while the bot is opped. A member whose host is not yet known is left alone until it is. A listed user who is not an op or a voice there is expelled too, and so is a listed user connecting from a host that matches no mask. The ban lasts until it expires or the next roster load lifts it, and `+i` keeps the stranger out after that. Nobody is expelled while the roster holds no `peers` handle.

Turning `private` off clears the setting but not the modes: an op sends `/mode #channel -si`. The channel's name still appears in `terraform.tfvars`, in state, in the bot's snapshot and so on the status page behind its token. Bot logs hold no channel text.

### Slot assignment

Before each start the bot runs `eggdrop-slot`, which lists the group's instances (`autoscaling:DescribeAutoScalingGroups`, which IAM cannot scope to a group) and reads each peer's `bots/<instance-id>.json` snapshot and `bots/<instance-id>.slot` marker. A peer holds the slot of the listed nick it wears, or the slot in a marker, if that file is at most 20 minutes old (a live bot's snapshot can be 16 minutes old). A peer with no snapshot yet, or on another nick, will take a free slot. The bot ranks these unsettled bots by instance id, takes the free slot of its rank, publishes the marker so peers booting a few seconds later see the slot as taken, and writes `/opt/eggdrop/slot.tcl`. The config then connects it as `nicks[slot]` to that slot's server first, with the slot's failover list after it ([Server discovery](#server-discovery)). The file lasts until the instance reboots, so a service restart keeps the slot.

Any failure (the group or a file unreadable, no instance id, the 60 s bound hit) writes nothing and the bot boots as a spare on the first server. So does a bot that finds every slot held. A spare claims a listed nick that no one in its channels has worn for two of its once-a-minute checks, then moves to that nick's server, at most once per 30 minutes. The wait lets a bot regaining its own nick go first. Several spares claim on alternating minutes, because EFnet disconnects both of two clients that take one nick at once. If the server refuses the claim, the spare drops it and leaves that nick alone for 30 minutes. A channel the bot cannot join stops holding up the claim 5 minutes after it connects. If exactly one peer runs another launch template version, as the second replacement of a refresh does, that peer is the one that retires, so the bot connects to its server (`set eggdrop_boot_server N`) and need not move after it claims the nick. The claim and the jump also remain the fallback for a bot whose slot server is down or whose nick is held by a stale connection.

The first replacement in a make-before-break refresh joins as a spare on the first server and moves once, after the bot it replaces leaves: both old bots hold their slots and either may retire, since the group's termination policy is the default and which instance a refresh retires is not documented. This limit is expected.

### Updating the image

With `image_ids` null, the launch templates take the latest Amazon Linux 2023 AMI when they are created, and keep it: later AWS releases do not show in `terraform plan`. The keel `ami-updater` module runs daily. Once a release is a day old it writes a new launch template version and points the group at it, so the next replacement (a Spot reclaim, a manual refresh) launches the new image. It starts an instance refresh itself only when a running bot's AMI is over `ami_max_age_days` old; that refresh uses the group's make-before-break preferences and launching hook, and the updater does nothing while a refresh runs or the site-down or group-size alarm fires. The alerts topic is notified when a running AMI is 7 days past `ami_max_age_days` old or the updater fails. Invoke the `eggdrop-ami-updater` function to run it on demand. If the updater writes a version between a `terraform plan` and its apply, that apply builds the next template version from the older image; the next daily run corrects it.

To pin instead, read the latest IDs with `aws ssm get-parameter --name /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-<arch>`, where `<arch>` is `arm64` or `x86_64`, and set `image_ids`. IDs are per region. A pin has no updater and no patch path: the image ages until you change the pin.

## Availability

Each bot publishes the `SiteUp` metric every minute while it is connected to the IRC server, whether or not it holds ops, and nothing while it is not. The status page's schedule writes a 0 for each minute no bot published, so the site is up while any bot is connected, and the alarm fires on any one bad minute of the last three. DOWN and RECOVERED emails, the episode record and the Spot capture of the status page all work from that one metric. With one bot, any replacement counts as an outage in the uptime figures, because the bot is off IRC until the replacement connects. With two or more, an outage is every bot off IRC at once.

A bot that sees less than the whole group also sends `GroupSize` in that call: how many of the `nicks` are in any of its channels, itself included. The `eggdrop-group-size` alarm fires when the smallest value stays below `min(bots, length(nicks))` for 20 minutes. Silence is not a breach: a whole group sends nothing, and `SiteUp` covers one that is off IRC. A recovered alarm clears some minutes after the last abnormal report (7 measured on a three-period alarm). It mails the status page's alert topic. The alarm costs 0.10 USD a month, and the metric bills only the hours it reports. It catches a dead bot, a bot that cannot connect, a bot on another network and a split between the bots. It is off while `active` is false.

The bots spread over the servers by nick slot, so one server's outage or restart leaves the other bot connected and opped, and the dropped bot cycles on and is re-opped by its peer. A split between their servers leaves an opped bot on each side. The seeds need to belong to one network: on separate networks each bot sees only itself, `GroupSize` reads 1 and the alarm fires.

A bot off its slot server also sends `OnSlotServer`, as 0, in that call (never with one server or an unlisted name). `GroupSize` cannot see two bots on one server. The `eggdrop-on-slot-server` alarm fires when zeros persist for 60 minutes, two jump gates, so a failover the bots cannot undo is noticed; silence is not a breach. It clears with the same lag, mails the same topic and costs the same.

Each bot sends its server events to the `/eggdrop/irc` log group (30-day retention, one stream per instance): the server it tries, its welcome, every disconnect and failed connect, and the text of an `ERROR` line or a 463 or 465 refusal. Channel and private text is never sent. A bot also writes `bots/<instance-id>.json` to the bot bucket when its state changes (member counts excluded) and at least every 15 minutes, and the status page's Bots section reads those: nick, ident (`$::botname`, which carries the bot's IPv6 address), the server entry and the name the server gives itself, when it connected, whether it is on its slot server, its user modes (marked "not deaf" when the deaf mode is missing), each channel's joined, opped and member count and its `protectops`, `bitch` and `revenge` settings, and the snapshot's age, marked stale past 20 minutes. Snapshots expire from the bucket after 7 days, so a retired instance's file does not linger. The Servers section lists each slot's server, the other discovered servers fastest first and any seed not among them, each with its last accept in 24 hours, its last failure or refusal and the reason, and its latest probe (below), then a `spread` row naming the strategy that chose the list. It reads the log newest first, the last hour, then 1 to 6 hours, then 6 to 24 hours, and stops once every entry has an accept and a failure; a window is read up to 20 pages, keeps its newest 2000 events, and is named as truncated if pages remain (the bots log under 300 an hour). Bots shutting down are not listed, and a snapshot that cannot be read shows as such. Both sections sit behind the token gate, never on `/public`.

### Server discovery

`server_spread` picks how the bots choose their servers. Leave it null to use `topology` where the network answers `LINKS` and `seeds` where it does not. With null, a `LINKS` that stops answering leaves a `topology` list in place for up to two days before `seeds` takes over. An explicit value never switches.

| `server_spread` | Servers | Slots are kept apart by |
|---|---|---|
| `topology` | Discovered from the seeds and `LINKS`, the network's server tree | Hops in the tree, so a split between two hubs leaves a bot on each side |
| `seeds` | Discovered from the seeds' addresses; `LINKS` is not asked | The seed host each was found through. List one round-robin name per region, such as `irc.eu.libera.chat` and `irc.us.libera.chat` |
| `static` | `irc_servers` as listed, with no discovery | Listed order: slot k starts at entry k and fails over to the entries after it |

With `topology` and `seeds`, `irc_servers` names where to start, such as `irc.efnet.org`. It is not the list the bots use. Once a day each bot, 10 minutes after its welcome and on its own slot minute:

1. Connects to every IPv6 address of each seed, notes the name each server gives itself and, with `topology`, asks for `LINKS`.
2. Probes every name found, over TLS on each seed port until one welcomes: it resolves the AAAA record, connects with a random nick, waits up to 30 seconds for the welcome and sends `QUIT`. A probe joins no channel and runs in the background, so the bot's PING replies are not blocked.
3. Gives slot 0 the fastest server that welcomed and each further slot the server farthest from the slots before it. The previous choice stands while it is as wide as a fresh one. While a chosen server is missing from the tree, as during a split, the choice is left alone for up to two days.
4. Orders each slot's failover list nearest first, so a bot stays on its side, with the seeds last, and publishes the lists as `bots/servers.json`.

Every bot fetches the list at boot and each minute, and rehashes, without leaving IRC, when its slot's list changes. Until one exists, or when it is over 7 days old, the bots use the seeds in listed order, starting at the entry of their slot. With `static` the bots always use `irc_servers` as listed; the daily probe connects only to those servers and publishes their order for the status page.

The result of each probe (the seconds taken, or `no AAAA`, `tls`, `timeout`, the server's `ERROR` line, or a refusal numeric such as `465` with its text) rides in the bot's snapshot, and the Servers section shows the newest across bots as a caption ("probe ok 1.3 s 2026-01-01 03:10Z"). A probe that dies or cannot publish its list reports why in a `probe` row in Servers, and a failed start is logged as `probe_failed`.

The status page gate verifies the token in a Lambda with a key in SSM, so it works while the bot is down.

## Privacy

The bot's console, which the systemd unit sends to the journal, never prints channel text on any server: the unit runs `eggdrop -t` with `console "jkcobxs"`, so public text, actions and channel notices (`p`) and private text (`m`) are left out, and joins, modes, misc, commands, bot and server notices and errors stay, for every channel. (`-n` would print every log line whatever `console` says.) The bots also log `/msg` and CTCP text sent to them (`logfile` flag `m`) under `logs/` on the instance disk until the instance is replaced. Channel text is never written to the server event log or the snapshots, which hold server names, nicks, channel names and counts.

Deaf additionally stops the server delivering channel text to the bot, where the server advertises `DEAF` in its 005 line: the bot sets the mode from that line on, and a server without the token gets no mode and the Bots section then reads "not deaf". The deaf letter is the one the server advertises, and is trusted as such (`D` on ircd-ratbox); if a server uses the token for something else, the status page still shows the mode string. The bots keep joins, parts, nick changes, modes and the member list, which the op sweep, name claim and slot rules need.

Deaf describes the bots, not the channel. Every channel member, every server operator on the path and every server that carries the channel sees the traffic. TLS protects only the hop between a client and its server. Treat channel text on a public network as public.

## Cost

About 3.75 USD a month for two bots, measured on one deployment in us-west-2 on 2026-12-24 at list price before tax: Spot 1.39 (two `t3.nano`, 0.0009 USD an hour each), two 8 GB gp3 root volumes 1.26, five alarms 0.50, the `SiteUp` metric 0.30, S3 requests 0.24 and CPU credits 0.05. `GroupSize`, `OnSlotServer` and the updater's `AmiAgeDays` bill only the hours they report, and CloudWatch's organization-wide free tier may cover some of the total. CloudFront and Lambda stay inside the free tier. `ident` costs nothing: an internet gateway has no charge. A Route 53 zone is yours to add: 0.50 USD a month at list price, plus 1 USD for a customer-managed DNSSEC key.

## Verification

```sh
terraform init -backend=false && terraform test
terraform -chdir=modules/<name> init -backend=false && terraform -chdir=modules/<name> test
pip install -r requirements-dev.txt && pytest
sh scripts/tests/run.sh
pre-commit run --all-files
```

Unit tests cannot start a bot. Before a release, build Eggdrop on Amazon Linux 2023, point the rendered config at a throwaway IRC server, and check that it joins, ops or voices a listed mask only in the channels that list it, ignores a stranger, ignores a non-owner's `status`, publishes `SiteUp` and answers `status`.

## Limits

- Each bot is one Spot instance, in whichever zone has capacity. A cached replacement connects in under a minute; the first boot on a new AMI compiles Eggdrop and populates the cache. A bot that has not reported ready 15 minutes after launch is abandoned and replaced.
- A terminating lifecycle hook holds a departing Spot instance for 120 s so the bot stays online until EC2 reclaims it, letting a replacement connect before the old bot drops. Back-to-back reclaims within that overlap still keep ops as long as Spot capacity exists for the replacement; simultaneous reclaims, or `bots = 1`, drop ops until someone re-ops a bot.
- With `ident`, tcp/113 is open to the internet and the built-in identd answers any querier with the bot's current nick, then stops listening. A stranger who connects while a bot is connecting uses up that attempt's answer, and the IRC server falls back to the `~` username. A server that queries over IPv4 gets no answer.
- Bots recognise each other by IPv6 address range. A bot connected over IPv4 (`ipv4_enabled`) is not recognised and is not opped by its peers.
- The launch hook is a separate resource, so on the first apply of a version that adds it the group's first instances can launch before it exists.
- Discovery trusts the network. Any server linked into it can list a server in `LINKS`, and the bots do not verify certificates, so a rogue server can draw a bot to a host of its choosing, where hostmasks prove nothing. On a network without services, such a server can already spoof any user to the bots.
- A dead server in a bot's list costs it one connection attempt (at most 20 s, `server-timeout`) before it moves on. The list holds only servers that welcomed the last probe, plus the seeds. If no server answers, no bot connects and the `SiteUp` alarm fires.
- The bot wearing `nicks[i]` moves to slot `i`'s server and jumps at most once per 30 minutes, so one server outage leaves the other bot on its own server. A bot whose slot server is down cycles on to the next server in its list and tries its slot server again after 30 minutes, so a down slot server costs one reconnect per 30 minutes at most. Bots with no listed name stay where they are. With fewer servers than names the slots wrap. While the bots share a server (one found, or before the jump), an outage moves them on together; ops survive only if someone else holds the channel, otherwise the first bot to join the empty channel gets ops and the peers op each other.
- Bots jump on staggered minutes (the minute modulo the bot count equals the slot), so never two at once. A bot jumps only once it has been connected for 5 minutes, and only while another listed bot is opped in every channel where it is opped itself, so moving never drops the last op. Without one it stays on its current server.
- A server split leaves each side with its bots, and the channel merge deops one side when the split heals. The peers op each other afterwards. `GroupSize` is the only signal.
- A list that mixes networks can land the bots on different networks, each seeing an empty channel and opping itself. `SiteUp` stays 1; only the `GroupSize` alarm notices.
- Nick collisions after a replacement: the old nick lingers on the server until it times out. The bot takes its alternate nick and reclaims the primary.
- `bots` is at most 10: the nick slots, snapshot reads and refresh headroom are sized for a handful.
- The status page lists only what the status-page core can see from AWS. The bot reports no host metrics.
