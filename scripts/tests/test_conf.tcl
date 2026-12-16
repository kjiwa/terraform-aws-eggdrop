# Runs the rendered eggdrop.conf in a child interpreter with Eggdrop's commands
# stubbed, and checks the slot, rotation, claim, jump and log-bind logic.
# Usage: tclsh test_conf.tcl DIR   (DIR holds <name>.conf; cwd is DIR)

set dir [lindex $argv 0]
set failures 0

proc check {name want got} {
  global failures
  if {$want ne $got} {
    puts stderr "FAIL: $name: expected '$want', got '$got'"
    incr failures
  }
}

# A bot with the given conf. slot is the content of slot.tcl, or empty for none.
# state is a dict: botnick, serveraddress, online, peers (opped nicks),
# present (nicks on the channel), joined (is the bot in the channel asked about),
# anyjoined (is it in any channel), instance_id (empty for none), discovered
# (slot to the line the probe prints for it; absent for no server list file).
proc boot {conf slot {state {}}} {
  global dir
  file delete -force slot.tcl
  if {$slot ne ""} {
    set fd [open slot.tcl w]
    puts $fd $slot
    close $fd
  }
  set i [interp create]
  $i eval {
    set server_adds {}
    set calls {}
    set binds {}
    set modules {}
    proc loadmodule {name} {lappend ::modules $name}
    proc logfile {args} {}
    proc server {cmd args} {lappend ::server_adds [join $args " "]}
    proc bind {type flags mask proc} {lappend ::binds [list $type $mask $proc]}
    proc putquick {args} {}
    proc putlog {args} {}
    proc utimer {args} {return t1}
    proc killutimer {args} {}
    proc unixtime {} {return $::now}
    proc channels {} {return $::chans}
    proc botonchan {{chan ""}} {expr {$chan eq "" ? $::anyjoined : $::joined}}
    proc onchan {nick chan} {expr {[lsearch -exact -nocase $::present $nick] >= 0}}
    proc chanlist {chan} {concat $::present [list $::botnick]}
    proc isop {nick chan} {expr {$chan in $::peerops && [lsearch -exact -nocase $::peers $nick] >= 0}}
    proc botisop {chan} {expr {$chan in $::botops}}
    proc console {args} {lappend ::calls [list console {*}$args]}
    proc isbotnick {nick} {string equal -nocase $nick $::botnick}
    proc jump {args} {lappend ::calls [list jump {*}$args]}
    proc rehash {} {lappend ::calls rehash}
    set exec_fails 0
    set discovered {}
    proc exec {args} {
      if {[lindex $args 2] eq "servers"} {
        if {$::exec_fails} {error "out of memory"}
        set slot [lindex $args 4]
        return [expr {[dict exists $::discovered $slot] ? [dict get $::discovered $slot] : ""}]
      }
      lappend ::calls [list exec {*}$args]
      return ""
    }
    proc eggdrop_up {} {expr {${::server-online} > 0}}
    rename source real_source
    proc source {path} {
      if {$path eq "scripts/eggdrop.tcl"} {return}
      uplevel 1 [list real_source $path]
    }
    set ::env(EGGDROP_INSTANCE_ID) i-0123456789abcdef0
    set ::serveraddress ""
    set ::server ""
    set ::now 100000
    set ::chans {#c}
    set ::botops {#c}
    set ::peers {}
    set ::peerops {#c}
    set ::present {}
    set ::joined 1
    set ::anyjoined 1
    set ::server-online 0
    set ::eggdrop_region us-west-2
    set ::eggdrop_servers_file servers.json
  }
  file delete -force servers.json
  dict set defaults online 0
  foreach {key value} [dict merge $defaults $state] {
    switch -- $key {
      botnick {$i eval [list set ::botnick $value]}
      serveraddress {$i eval [list set ::serveraddress $value]}
      online {$i eval [list set ::server-online $value]}
      chans {$i eval [list set ::chans $value]}
      botops {$i eval [list set ::botops $value]}
      peers {$i eval [list set ::peers $value]}
      peerops {$i eval [list set ::peerops $value]}
      present {$i eval [list set ::present $value]}
      joined {$i eval [list set ::joined $value]}
      anyjoined {$i eval [list set ::anyjoined $value]}
      discovered {
        close [open servers.json w]
        $i eval [list set ::discovered $value]
      }
      instance_id {
        if {$value eq ""} {
          $i eval {unset ::env(EGGDROP_INSTANCE_ID)}
        }
      }
    }
  }
  set fd [open [file join $dir $conf.conf]]
  set text [read $fd]
  close $fd
  $i eval $text
  return $i
}

proc servers {i} {$i eval {set server_adds}}
proc calls {i} {$i eval {set calls}}

proc claim {i {minute 0}} {$i eval [list eggdrop_claim_nick [format %02d $minute] 0 0 0 0]}

# No slot file: a spare, under a name of its own so that keep-nick never chases
# a listed one.
set i [boot two_by_three ""]
check "no slot: nick" najudef0 [$i eval {set nick}]
check "no slot: ident" najudef0 [$i eval {set username}]
check "no slot: altnick" naju? [$i eval {set altnick}]
check "no slot: servers in listed order" \
  {{a.example.net +6697} {b.example.net +7000} {c.example.net +6697}} [servers $i]

# Slot 1 of 2 nicks over 3 servers: the nick and the first server follow the
# slot, the rest stay as failover in rotated order.
set i [boot two_by_three "set eggdrop_boot_slot 1"]
check "slot 1: nick" zera [$i eval {set nick}]
check "slot 1: ident" zera [$i eval {set username}]
check "slot 1: realname" zera [$i eval {set realname}]
check "slot 1: altnick keeps the first nick" naju? [$i eval {set altnick}]
check "slot 1: servers rotated" \
  {{b.example.net +7000} {c.example.net +6697} {a.example.net +6697}} [servers $i]
check "slot 1: canonical list unchanged" \
  {{a.example.net +6697} {b.example.net +7000} {c.example.net +6697}} [list {*}[$i eval {set eggdrop_seed_servers}]]

set i [boot two_by_three "set eggdrop_boot_slot 0"]
check "slot 0: nick" naju [$i eval {set nick}]
check "slot 0: servers" \
  {{a.example.net +6697} {b.example.net +7000} {c.example.net +6697}} [servers $i]

# Three nicks over two servers: the index wraps.
set i [boot three_by_two "set eggdrop_boot_slot 2"]
check "slot 2 of 3: nick" kali [$i eval {set nick}]
check "slot 2 of 3: servers wrap to the first" \
  {{a.example.net +6697} {b.example.net +7000}} [servers $i]
set i [boot three_by_two "set eggdrop_boot_slot 1"]
check "slot 1 of 3 on 2 servers" \
  {{b.example.net +7000} {a.example.net +6697}} [servers $i]

# The first server entry is the slot server, so a bot that boots there never jumps.
set i [boot two_by_three "set eggdrop_boot_slot 1" {botnick zera serveraddress b.example.net:+7000}]
check "slot boot: on its slot server" 1 [$i eval {eggdrop_on_slot_server}]
check "slot boot: slot server is the first added" [lindex [servers $i] 0] [join [$i eval {eggdrop_slot_server}] " "]

# A spare whose retiring peer holds slot 1 takes that server under its own name,
# and claims a listed nick once it has been free for two ticks.
set i [boot two_by_three "set eggdrop_boot_server 1"]
check "spare: takes no listed nick" najudef0 [$i eval {set nick}]
check "spare: servers rotated to the retiring peer's" \
  {{b.example.net +7000} {c.example.net +6697} {a.example.net +6697}} [servers $i]
set i [boot two_by_three "set eggdrop_boot_server 2"]
check "spare: index past the nicks is ignored" \
  {{a.example.net +6697} {b.example.net +7000} {c.example.net +6697}} [servers $i]
set i [boot two_by_three "set eggdrop_boot_server 1" {botnick najudef0 online 99000 serveraddress b.example.net:+7000 present {zera}}]
claim $i
check "spare: leaves a just-freed nick to its holder" najudef0 [$i eval {set ::nick}]
claim $i
check "spare: claims the nick that stays free" naju [$i eval {set ::nick}]

# A bad slot file is ignored.
foreach {label content} [list \
  not-a-number "set eggdrop_boot_slot x" \
  out-of-range "set eggdrop_boot_slot 2" \
  negative "set eggdrop_boot_slot -3" \
  syntax-error "set eggdrop_boot_slot \{" \
  other-command "exit 3" \
  trailing-code "set eggdrop_boot_slot 1; exit 3"] {
  set i [boot two_by_three $content]
  check "bad slot ($label): nick" najudef0 [$i eval {set nick}]
  check "bad slot ($label): servers" \
    {{a.example.net +6697} {b.example.net +7000} {c.example.net +6697}} [servers $i]
}

# A rehash keeps a claimed name.
set i [boot two_by_three "set eggdrop_boot_slot 0" {botnick zera}]
check "rehash keeps the claimed nick" zera [$i eval {set nick}]

# Without an instance id the spare name ends in the process id.
set i [boot two_by_three "" {instance_id ""}]
check "no instance id: spare nick from the pid" \
  naju[string range [pid] end-3 end] [$i eval {set nick}]
set i [boot two_by_three "" {botnick najudef0}]
check "rehash keeps the spare nick" najudef0 [$i eval {set nick}]

# Claiming: a bot that holds no listed name takes the first no one has worn for
# two ticks. With several such bots, each claims only on its own minutes, so two
# never send the same NICK, however late either started counting.
proc claimed {state {minutes {0 1}}} {
  set i [boot two_by_three "" [dict merge {botnick najudef0 online 99000} $state]]
  foreach minute $minutes {
    claim $i $minute
  }
  $i eval {set ::nick}
}
proc minutes {count} {
  set all {}
  for {set tick 0} {$tick < $count} {incr tick} {
    lappend all [expr {$tick % 60}]
  }
  return $all
}
check "claim: first free name" zera [claimed {present {naju}}]
check "claim: none free" najudef0 [claimed {present {naju zera}} [minutes 5]]
check "claim: second of two spares leaves even minutes to the first" najudef0 \
  [claimed {present {naju naju0abc}} {1 2 4 6}]
check "claim: second of two spares takes odd minutes" zera \
  [claimed {present {naju naju0abc}} {2 3}]
check "claim: first of two spares leaves odd minutes" najudef0 \
  [claimed {present {naju najufff0}} {0 1 3 5}]
check "claim: first of two spares takes even minutes" zera \
  [claimed {present {naju najufff0}} {3 4}]
check "claim: third of three spares waits for its minute" najudef0 \
  [claimed {present {naju naju0abc naju7}} {0 1 3 4}]
check "claim: third of three spares takes it" zera \
  [claimed {present {naju naju0abc naju7}} {4 5}]
check "claim: a stranger is not a spare" zera \
  [claimed {present {naju alice najubob}} {0 1}]
check "claim: waits to be in every channel" najudef0 \
  [claimed {present {naju} joined 0 online 99900}]
check "claim: a channel it cannot join stops holding it after 300 s" zera \
  [claimed {present {naju} joined 0}]
check "claim: in no channel it claims nothing" najudef0 \
  [claimed {joined 0 anyjoined 0} [minutes 5]]
set i [boot two_by_three "" {botnick najudef0 online 99000 present {zera}}]
claim $i
$i eval {set ::present {naju zera}}
claim $i
$i eval {set ::present {zera}}
claim $i
check "claim: a name taken in between starts over" najudef0 [$i eval {set ::nick}]

# The nick unchanged a tick after a claim means the server refused it: a
# stranger outside the bot's channels holds it. keep-nick must stop chasing it.
check "refused claim: back to the spare nick" najudef0 [claimed {present {zera}} [minutes 3]]
check "refused claim: not retried at once" najudef0 [claimed {present {zera}} [minutes 20]]
check "refused claim: retried later" naju [claimed {present {zera}} [minutes 34]]
check "refused claim: the next free name is tried" zera [claimed {} [minutes 3]]

# A pending claim does not outlive the connection or a rehash.
set i [boot two_by_three "" {botnick najudef0 online 99000 present {zera}}]
claim $i
claim $i
$i eval {set ::server-online 0}
claim $i
check "disconnected with a claim pending: back to the spare nick" najudef0 [$i eval {set ::nick}]
set i [boot two_by_three "" {botnick najudef0 online 99000 present {zera}}]
claim $i
claim $i
set fd [open [file join $dir two_by_three.conf]]
$i eval [read $fd]
close $fd
claim $i
claim $i
check "rehash with a claim pending: the name is not penalised" naju [$i eval {set ::nick}]

# altnick has a spare's shape, so a bot wearing it takes its turn among them.
set i [boot long_nick ""]
check "long first nick: spare" eggdrdef0 [$i eval {set nick}]
check "long first nick: altnick" eggdr? [$i eval {set altnick}]

# Jump gate: slot minute, 1800 s since the last move, a peer opped, off the
# slot server.
proc take {i minute} {
  $i eval [list eggdrop_take_server $minute 0 0 0 0]
  calls $i
}
set off {botnick zera serveraddress a.example.net:+6697 online 99000 peers {naju}}
set i [boot two_by_three "set eggdrop_boot_slot 1" $off]
check "jump: other minute" {} [take $i 2]
check "jump: slot minute with an opped peer" {{jump b.example.net +7000}} [take $i 3]
check "jump: gate holds for 1800 s" {{jump b.example.net +7000}} [take $i 5]
$i eval {incr ::now 1800}
check "jump: gate expires" {{jump b.example.net +7000} {jump b.example.net +7000}} [take $i 7]

set i [boot two_by_three "set eggdrop_boot_slot 1" {botnick zera serveraddress a.example.net:+6697 online 99000}]
check "jump: no opped peer, no jump" {} [take $i 3]
set i [boot two_by_three "set eggdrop_boot_slot 1" [dict merge $off {chans {#c #lost}}]]
check "jump: a channel with no bot op does not block" {{jump b.example.net +7000}} [take $i 3]
set i [boot two_by_three "set eggdrop_boot_slot 1" [dict merge $off {chans {#c #mine} botops {#c #mine}}]]
check "jump: an op the peer lacks blocks" {} [take $i 3]
set i [boot two_by_three "set eggdrop_boot_slot 1" [dict merge $off {online 99900 botops {}}]]
check "jump: waits to learn its ops after connecting" {} [take $i 3]
set i [boot two_by_three "set eggdrop_boot_slot 1" {botnick zera serveraddress b.example.net:+7000 online 99000 peers {naju}}]
check "jump: already on the slot server" {} [take $i 3]
set i [boot two_by_three "" {botnick naju? serveraddress a.example.net:+6697 online 99000 peers {zera}}]
check "jump: no listed name, no jump" {} [take $i 0]

# A published server list replaces the seeds, per slot.
set lists {0 {us.example.net +6697 us2.example.net +9999} 1 {eu.example.net +6697 eu2.example.net +6697} -1 {any.example.net +6697}}
set i [boot one_server "set eggdrop_boot_slot 1" [list discovered $lists]]
check "discovered: slot 1 boots on its list" {{eu.example.net +6697} {eu2.example.net +6697}} [servers $i]
set i [boot one_server "" [list discovered $lists]]
check "discovered: a spare boots on the spare list" {{any.example.net +6697}} [servers $i]
set i [boot one_server "set eggdrop_boot_server 1" [list discovered $lists]]
check "discovered: a spare for a retiring peer takes its slot's list" {{eu.example.net +6697} {eu2.example.net +6697}} [servers $i]
foreach {label line} {empty {} odd {eu.example.net} injected {[exit] +6697} no-port {eu.example.net 6697}} {
  set i [boot two_by_three "set eggdrop_boot_slot 1" [list discovered [dict create 1 $line]]]
  check "discovered ($label): the seeds" \
    {{b.example.net +7000} {c.example.net +6697} {a.example.net +6697}} [servers $i]
}
set i [boot one_server "" [list botnick naju serveraddress eu.example.net:+6697 online 99000 peers {zera} discovered $lists]]
check "discovered: jumps to its slot server" {{jump us.example.net +6697}} [take $i 0]
set i [boot one_server "" [list botnick zera serveraddress eu.example.net:+6697 online 99000 peers {naju} discovered $lists]]
check "discovered: stays when already on it" {} [take $i 1]
$i eval {set ::discovered {1 {new.example.net +6697 eu.example.net +6697}}}
file mtime servers.json [expr {[file mtime servers.json] + 5}]
check "discovered: a rewritten list moves the slot server" {{jump new.example.net +6697}} [take $i 1]
# Eggdrop's failover list is built when the config is read, so a changed list
# for the bot's slot takes a rehash.
proc follow {i} {
  $i eval {eggdrop_follow_server_list 0 0 0 0 0}
  calls $i
}
set i [boot one_server "set eggdrop_boot_slot 1" [list botnick zera online 99000 discovered $lists]]
check "follow: nothing to do for the list it booted with" {} [follow $i]
$i eval {set ::discovered {1 {new.example.net +6697 eu.example.net +6697}}}
file mtime servers.json [expr {[file mtime servers.json] + 5}]
check "follow: a changed list rehashes" rehash [follow $i]
set i [boot one_server "set eggdrop_boot_slot 1" [list botnick naju online 99000 discovered $lists]]
check "follow: a rehash loads the list of the nick the bot wears" \
  {{us.example.net +6697} {us2.example.net +9999}} [servers $i]
set i [boot one_server "" [list botnick najudef0 online 99000 discovered $lists]]
$i eval {set ::discovered {-1 {new.example.net +6697}}}
file mtime servers.json [expr {[file mtime servers.json] + 5}]
check "follow: a spare does not rehash" {} [follow $i]

# The 7-day limit is applied by the probe script, so an unchanged file is read again.
set i [boot one_server "" [list botnick naju online 99000 discovered $lists]]
$i eval {set ::discovered {}}
$i eval {incr ::now 3600}
check "an unchanged list that went stale gives way to the seeds" \
  {a.example.net +6697} [$i eval {join [lindex [eggdrop_server_list 0] 0] " "}]
set i [boot one_server "" [list botnick naju online 99000 discovered $lists]]
$i eval {set ::eggdrop_discovered {}; set ::exec_fails 1}
$i eval {eggdrop_server_list 0}
$i eval {set ::exec_fails 0}
check "a failed read is not remembered" \
  {us.example.net +6697} [$i eval {join [lindex [eggdrop_server_list 0] 0] " "}]

set i [boot one_server "" {botnick naju serveraddress x.example.net:+6697 online 99000 peers {zera}}]
check "one seed, no list: nowhere to jump" {} [take $i 0]

set i [boot static "set eggdrop_boot_slot 1" [list botnick zera online 99000 discovered $lists]]
check "static: the list comes from irc_servers, whatever was published" \
  {{b.example.net +7000} {a.example.net +6697}} [$i eval {eggdrop_server_list 1}]

set i [boot two_by_three "" {botnick zera online 99000}]
$i eval {eggdrop_probe_servers 01 0 0 0 0}
check "the probe gets the list file, the slot count and the seeds" \
  {servers.json 2 auto a.example.net:+6697 b.example.net:+7000 c.example.net:+6697} \
  [lrange [lindex [calls $i] 0] 4 9]
file delete servers.json

# Eggdrop points a joining console at one channel, so the terminal's, which the
# journal records, is reset to all of them.
set i [boot two_by_three ""]
foreach bind [$i eval {set binds}] {
  lassign $bind type mask proc
  if {$type eq "chon" && $mask eq "-HQ"} {
    $i eval [list $proc -HQ 1]
  }
}
check "the terminal console shows every channel" {{console 1 *}} [calls $i]

# Server events come from the bot's own server log only. Channel text, private
# text and notices carry other levels or channels and must not forge one.
set i [boot two_by_three "" {online 1}]
$i eval {eggdrop_log_trying s * "Trying server a.example.net:+6697"}
check "genuine trying line sets the attempt" a.example.net:+6697 [$i eval {set eggdrop_attempt}]
set i [boot two_by_three "" {online 1}]
$i eval {eggdrop_log_trying p #c "<mallory> Trying server evil.example.net:+6697"}
$i eval {eggdrop_log_trying m * "\[mallory!x@y\] Trying server evil.example.net:+6697"}
$i eval {eggdrop_log_trying ms * "\[mallory!x@y to bot\] Trying server evil.example.net:+6697"}
$i eval {eggdrop_log_trying s * "-NOTICE- Trying server evil.example.net:+6697"}
check "forged trying lines change nothing" "" [$i eval {set eggdrop_attempt}]
check "forged trying lines log nothing" {} [calls $i]
foreach handler {eggdrop_log_failed eggdrop_log_dropped} {
  set i [boot two_by_three "" {online 0}]
  $i eval [list $handler p #c "<mallory> Failed connect to evil.example.net:+6697 (x) Disconnected from evil"]
  $i eval [list $handler m * "\[mallory!x@y\] Timeout: connect to evil"]
  check "forged line ($handler) logs nothing" {} [calls $i]
}
set i [boot two_by_three "" {online 0}]
$i eval {eggdrop_log_failed s * "Failed connect to a.example.net:+6697 (Connection refused)"}
check "genuine failed line logs" 1 [llength [calls $i]]
set i [boot two_by_three "" {online 0}]
$i eval {eggdrop_log_dropped s * "Disconnected from a.example.net:+6697"}
check "genuine disconnect line logs" 1 [llength [calls $i]]

# The launch hook is released once the bot is in every channel, when a
# channel's NAMES list ends as well as on the minute tick, and only once.
set i [boot two_by_three "" {botnick naju online 99900 joined 0}]
$i eval {eggdrop_release_on_names irc.example.net 366 "naju #c :End of /NAMES list."}
check "not in every channel and under 300 s: wait" {} [calls $i]
$i eval {incr ::now 300}
$i eval {eggdrop_release_launch 0 0 0 0 0}
check "300 s after connecting: release" {{exec /usr/local/bin/eggdrop-ready eggdrop launching}} [calls $i]
set i [boot two_by_three "" {botnick naju online 99900 joined 1}]
check "the names handler lets the built-in one run" 0 [$i eval {eggdrop_release_on_names irc.example.net 366 "naju #c :End of /NAMES list."}]
check "the bot in every channel releases at once" {{exec /usr/local/bin/eggdrop-ready eggdrop launching}} [calls $i]
$i eval {eggdrop_release_launch 0 0 0 0 0}
check "the hook is released once" 1 [llength [calls $i]]
set i [boot two_by_three "" {botnick naju online 0 joined 1}]
$i eval {eggdrop_release_on_names irc.example.net 366 "naju #c :End of /NAMES list."}
check "disconnected: nothing to release" {} [calls $i]

# The built-in ident server is loaded only when asked for, and answers on 113.
set i [boot ident_on ""]
check "ident: module loaded" 1 [expr {[lsearch -exact [$i eval {set modules}] ident] >= 0}]
check "ident: built-in server" 1 [$i eval {set ident-method}]
check "ident: port" 113 [$i eval {set ident-port}]
check "ident: username is the nick" najudef0 [$i eval {set username}]
set i [boot two_by_three ""]
check "ident off: module not loaded" -1 [lsearch -exact [$i eval {set modules}] ident]
check "ident off: no ident settings" 0 [$i eval {info exists ident-method}]

if {$failures > 0} {
  puts stderr "$failures failed"
  exit 1
}
puts ok
