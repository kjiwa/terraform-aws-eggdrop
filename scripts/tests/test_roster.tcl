# Runs the rendered eggdrop.tcl in a child interpreter with Eggdrop's commands
# stubbed, and checks the flag grants, the member sweep, channel settings, ban
# lifting, private channels (modes, invites, expulsion), the load's single
# handler, reset and the heartbeat.
# Usage: tclsh test_roster.tcl DIR   (DIR holds roster.tcl)

set dir [lindex $argv 0]
set failures 0

proc check {name want got} {
  global failures
  if {$want ne $got} {
    puts stderr "FAIL: $name: expected '$want', got '$got'"
    incr failures
  }
}

proc boot {{earlier_procs {}}} {
  global dir
  set i [interp create]
  $i eval {
    set bound {}
    set timers {}
    set chattrs {}
    set rechecks {}
    set chancalls {}
    set killed {}
    set pushed {}
    set memberhandles {opnick bob voicenick carol voicednick carol oppednick bob strangernick * ownernick alice peernick peers listednick bob}
    set memberflags {{bob #guarded} {o a} {bob #plain} {o a} {carol #plain} {g v} {carol #secret} {g v} {alice #guarded} {o a f m} {alice #secret} {o a f m} {peers #guarded} {o a f m} {peers #plain} {o a f m} {peers #secret} {o a f m}}
    set members {#plain {opnick voicenick voicednick oppednick strangernick} #secret {ownernick voicenick peernick strangernick listednick}}
    proc chanlist {channel} {
      if {[dict exists $::members $channel]} {return [dict get $::members $channel]}
      return {}
    }
    proc isop {nick channel} {expr {$nick eq "oppednick" || $channel eq "#secret"}}
    proc isvoice {nick channel} {expr {$nick eq "voicednick"}}
    proc nick2hand {nick channel} {dict get $::memberhandles $nick}
    proc matchattr {handle flags channel} {
      set key [list $handle $channel]
      if {![dict exists $::memberflags $key]} {return 0}
      expr {[string index $flags 1] in [dict get $::memberflags $key]}
    }
    set hosts {}
    proc userlist {args} {dict keys $::hosts}
    proc getuser {handle type} {dict get $::hosts $handle}
    proc validuser {handle} {dict exists $::hosts $handle}
    proc getchanhost {nick channel} {return "u@$nick.example"}
    proc isbotnick {nick} {expr {$nick eq "bot"}}
    set botnick bot
    set invitelist {#secret {{*!*@stale.example setter 0 0 0}} #plain {{*!*@stale2.example setter 0 0 0}}}
    proc chaninvites {channel} {dict get $::invitelist $channel}
    set invited {}
    set uninvited {}
    proc newchaninvite {args} {lappend ::invited $args}
    proc killchaninvite {channel mask} {lappend ::uninvited [list $channel $mask]}
    set banned {}
    set kicked {}
    proc newchanban {args} {lappend ::banned $args}
    proc putkick {channel nick reason} {lappend ::kicked [list $channel $nick $reason]}
    proc setudef {args} {}
    set chanmodes eIb,k,l,imnpstS
    # As in Eggdrop: before the first server welcome no key is set, and get raises.
    proc isupport {cmd key} {
      if {$cmd eq "isset"} {return [info exists ::chanmodes]}
      if {![info exists ::chanmodes]} {error "key \"$key\" is not set"}
      return $::chanmodes
    }
    set logged {}
    proc putlog {text} {lappend ::logged $text}
    set opped 1
    proc pushmode {channel mode nick} {lappend ::pushed [list $channel $mode $nick]}
    set sent {}
    set reloads 0
    set bans {#guarded {{*!*@a.example setter 0 0 0} {*!*@b.example setter 0 0 0}} #plain {{*!*@c.example setter 0 0 0}} #secret {}}
    # As in Eggdrop: a new proc goes to the head of its type and mask, which is
    # run from the head, and a proc bound again keeps its place.
    proc bind {type flags mask proc} {
      set key [list $type $mask]
      set entries [expr {[dict exists $::bound $key] ? [dict get $::bound $key] : {}}]
      set at [lsearch -exact -index 1 $entries $proc]
      if {$at < 0} {
        set entries [linsert $entries 0 [list $flags $proc]]
      } else {
        lset entries $at 0 $flags
      }
      dict set ::bound $key $entries
    }
    proc unbind {type flags mask proc} {
      set key [list $type $mask]
      set at [lsearch -exact -index 1 [dict get $::bound $key] $proc]
      dict set ::bound $key [lreplace [dict get $::bound $key] $at $at]
    }
    # The argument is a bind type, or else a pattern for type, mask or proc.
    proc binds {pattern} {
      set is_type [expr {$pattern in [lmap key [dict keys $::bound] {lindex $key 0}]}]
      set found {}
      dict for {key entries} $::bound {
        lassign $key type mask
        foreach entry $entries {
          lassign $entry flags proc
          if {$is_type ? $type eq $pattern : [string match $pattern $type] || [string match $pattern $mask] || [string match $pattern $proc]} {
            lappend found [list $type $flags $mask 0 $proc]
          }
        }
      }
      return $found
    }
    proc deluser {handle} {dict unset ::hosts $handle}
    proc adduser {handle mask} {dict set ::hosts $handle [list $mask]}
    proc setuser {handle type mask} {
      lappend ::rechecks [list $handle [lsearch -all -inline -index 0 $::chattrs $handle]]
      dict with ::hosts {lappend $handle $mask}
    }
    proc chattr {handle flags channel} {lappend ::chattrs [list $handle $flags $channel]}
    set chansettings {#guarded {protectops 1 bitch 1 revenge 1 private 0 ban-time 120} #plain {protectops 0 bitch 0 revenge 0 private 0 ban-time 120} #secret {protectops 1 bitch 1 revenge 1 private 0 ban-time 120}}
    proc channel {args} {
      if {[lindex $args 0] eq "get"} {
        return [dict get $::chansettings [lindex $args 1] [lindex $args 2]]
      }
      lappend ::chancalls $args
      if {[lindex $args 0] eq "set"} {
        foreach flag {+private -private} {
          if {$flag in $args} {
            dict set ::chansettings [lindex $args 1] private [string match +* $flag]
          }
        }
      }
    }
    proc botonchan {channel} {return 1}
    proc botisop {channel} {return $::opped}
    proc channels {} {return {#guarded #plain #secret}}
    proc utimer {args} {lappend ::timers $args; return t1}
    proc banlist {channel} {dict get $::bans $channel}
    proc killchanban {channel mask} {lappend ::killed [list $channel $mask]}
    proc reload {} {incr ::reloads}
    proc putserv {text} {lappend ::sent $text}
  }
  foreach proc $earlier_procs {
    $i eval [list bind evnt - userfile-loaded $proc]
  }
  set fd [open [file join $dir roster.tcl]]
  set text [read $fd]
  close $fd
  $i eval $text
  return $i
}

# The procs bound to a type and mask, in the order Eggdrop runs them.
proc handlers {i type mask} {
  set found {}
  foreach b [$i eval [list binds $type]] {
    lassign $b btype flags bmask hits proc
    if {$bmask eq $mask} {
      lappend found $proc
    }
  }
  return $found
}

set i [boot]
check "no channel setting is applied while the script is sourced" {} \
  [lsearch -all -inline -index 0 [$i eval {set chancalls}] set]
# A rehash re-reads the channel file after the script is sourced, so settings
# applied at source time are lost: only what the load handler does counts.
$i eval {set chancalls {}}
foreach proc [handlers $i evnt userfile-loaded] {
  $i eval [list $proc userfile-loaded]
}

check "one handler runs a userfile load, so its steps have one order" 1 \
  [llength [handlers $i evnt userfile-loaded]]
set upgraded [boot {eggdrop_load_users eggdrop_schedule_grant_members eggdrop_prune_channels eggdrop_clear_bans eggdrop_set_channels eggdrop_set_invites}]
check "a rehash from v0.19.0 leaves only the coordinator bound" eggdrop_userfile_loaded \
  [handlers $upgraded evnt userfile-loaded]

set grants [$i eval {set chattrs}]
# Eggdrop rechecks a handle's channel members on every setuser HOSTS, and +bitch
# deops those without +o.
set rechecks [$i eval {set rechecks}]
check "every handle with several masks gets the later ones" {bob peers} \
  [lsort -unique [lmap recheck $rechecks {lindex $recheck 0}]]
foreach recheck $rechecks {
  lassign $recheck handle held
  check "$handle holds all its grants when a later mask is added" \
    [lsearch -all -inline -index 0 $grants $handle] $held
}
check "peers are friends, masters and ops in every channel" \
  {{peers |+fmao #guarded} {peers |+fmao #plain} {peers |+fmao #secret}} \
  [lsearch -all -inline -index 0 $grants peers]
check "the owner is +fmao in a channel that lists it" 1 \
  [expr {[lsearch -exact $grants {alice |+fmao #guarded}] >= 0}]
check "the owner has nothing in a channel that omits it" {} \
  [lsearch -all -inline -index 2 [lsearch -all -inline -index 0 $grants alice] #plain]
check "a user is +ao, without friend or master" \
  {{bob |+ao #guarded} {bob |+ao #plain}} \
  [lsearch -all -inline -index 0 $grants bob]

check "a voice is +gv, without op" \
  {{carol |+gv #plain} {carol |+gv #secret}} \
  [lsearch -all -inline -index 0 $grants carol]

$i eval eggdrop_grant_members
check "the sweep ops an unopped op, voices an unvoiced voice, and skips the rest" \
  {{{#plain} +o opnick} {{#plain} +v voicenick}} \
  [$i eval {set pushed}]
check "a userfile load schedules the sweep" 1 \
  [expr {[lsearch -exact [$i eval {set timers}] {5 eggdrop_grant_members}] >= 0}]

set chancalls [$i eval {set chancalls}]
check "a userfile load applies a toggled channel's settings" 1 \
  [expr {[lsearch -exact $chancalls {set #guarded +protectops +bitch +revenge -private chanmode +nt revenge-mode 3 ban-time 120}] >= 0}]
check "a userfile load applies a default channel's settings" 1 \
  [expr {[lsearch -exact $chancalls {set #plain +protectops -bitch -revenge -private chanmode +nt revenge-mode 3 ban-time 120}] >= 0}]
check "a private channel is secret and invite-only" 1 \
  [expr {[lsearch -exact $chancalls {set #secret +protectops +bitch +revenge +private chanmode +ntsi revenge-mode 3 ban-time 120}] >= 0}]

check "a snapshot lists the settings enabled on a channel" \
  {{"name":"","joined":true,"opped":true,"settings":["protectops","bitch","revenge"]}} \
  [$i eval {eggdrop_channel_json #guarded 0}]
check "a snapshot lists none for a channel with all disabled" \
  {{"name":"","joined":true,"opped":true,"settings":[]}} \
  [$i eval {eggdrop_channel_json #plain 0}]
check "a snapshot lists a private channel's setting" \
  {{"name":"","joined":true,"opped":true,"settings":["protectops","bitch","revenge","private"]}} \
  [$i eval {eggdrop_channel_json #secret 0}]

proc join_as {i nick uhost handle channel} {
  $i eval {set banned {}; set kicked {}}
  foreach proc [handlers $i join *] {
    $i eval [list $proc $nick $uhost $handle $channel]
  }
  return [list [$i eval {set banned}] [$i eval {set kicked}]]
}

check "a join handler is bound for every channel" 1 [llength [handlers $i join *]]
set stranger [join_as $i badnick u@bad.example * #secret]
check "a stranger joining a private channel is banned by ident and host" \
  {{{#secret} *!u@bad.example bot {private channel} 120}} [lindex $stranger 0]
check "a stranger joining a private channel is kicked" \
  {{{#secret} badnick {private channel}}} [lindex $stranger 1]
check "a user listed only elsewhere is expelled from a private channel" 1 \
  [llength [lindex [join_as $i bobnick u@host.example bob #secret] 1]]
foreach {who nick handle} {owner ownernick alice voice voicenick carol peer peernick peers} {
  check "the $who joining a private channel is left alone" {{} {}} \
    [join_as $i $nick u@x.example $handle #secret]
}
check "a member whose host is not yet known is left alone" {{} {}} \
  [join_as $i badnick {} * #secret]
check "a member whose host has no ident or no host is left alone" {{} {}} \
  [join_as $i badnick @bad.example * #secret]
$i eval {set opped 0}
check "a join while the bot is not opped is left to the sweep" {{} {}} \
  [join_as $i badnick u@bad.example * #secret]
$i eval {set opped 1}
check "the bot joining a private channel is left alone" {{} {}} \
  [join_as $i bot u@x.example * #secret]
check "a stranger joining a public channel is left alone" {{} {}} \
  [join_as $i badnick u@bad.example * #plain]
$i eval {proc validuser {handle} {return 0}}
check "nobody is expelled while the roster is not loaded" {{} {}} \
  [join_as $i badnick u@bad.example * #secret]
$i eval {proc validuser {handle} {dict exists $::hosts $handle}}

proc sweep {i} {
  $i eval {set banned {}; set kicked {}}
  foreach proc [handlers $i time "* * * * *"] {
    if {$proc eq "eggdrop_expel_sweep"} {
      $i eval [list $proc 0 0 0 0 0]
    }
  }
  return [lsort [lmap kick [$i eval {set kicked}] {lrange $kick 0 1}]]
}
check "the sweep expels strangers and unlisted users in a private channel only" \
  {{{#secret} listednick} {{#secret} strangernick}} [sweep $i]
$i eval {set opped 0}
check "the sweep does nothing while the bot is not opped" {} [sweep $i]
$i eval {set opped 1}

check "every ban is lifted on a userfile load" \
  [lsort [list {{#guarded} *!*@a.example} {{#guarded} *!*@b.example} {{#plain} *!*@c.example}]] \
  [lsort [$i eval {set killed}]]

$i eval {set chanmodes b,k,l,imnpst; set chancalls {}}
$i eval {eggdrop_set_channels}
check "without invite lists a private channel is +s only, and any +i is lifted" 1 \
  [expr {[lsearch -exact [$i eval {set chancalls}] {set #secret +protectops +bitch +revenge +private chanmode +nts-i revenge-mode 3 ban-time 120}] >= 0}]
check "a server without invite lists is logged" 1 [llength [$i eval {set logged}]]
$i eval {set chanmodes eIb,k,l,imnpstS; set chancalls {}; set timers {}}
foreach proc [handlers $i isupport CHANMODES] {
  $i eval [list $proc CHANMODES 1 eIb,k,l,imnpstS]
}
foreach timer [$i eval {set timers}] {
  $i eval [lindex $timer 1]
}
check "a new CHANMODES re-applies the settings" 1 \
  [expr {[lsearch -exact [$i eval {set chancalls}] {set #secret +protectops +bitch +revenge +private chanmode +ntsi revenge-mode 3 ban-time 120}] >= 0}]

check "a private channel's old invites are removed" {{{#secret} *!*@stale.example}} \
  [$i eval {set uninvited}]
check "one load invites the masks of a private channel's ops, voices and peers, and nobody else" \
  [lsort {{{#secret} *!*@2001:db8:1:1:*} {{#secret} *!*@2001:db8:1:2:*} {{#secret} *!*alice@host.example} {{#secret} *!*carol@host.example}}] \
  [lsort [lmap invite [$i eval {set invited}] {list [lindex $invite 0] [lindex $invite 1]}]]
check "every invite is permanent and sticky" {{0 sticky}} \
  [lsort -unique [lmap invite [$i eval {set invited}] {list [lindex $invite 4] [lindex $invite 5]}]]

proc reset {i handle} {
  $i eval {set reloads 0; set sent {}}
  set proc [lindex [handlers $i msg reset] 0]
  $i eval [list $proc bot bot!x@y $handle ""]
  return [list [$i eval {set reloads}] [llength [$i eval {set sent}]]]
}

check "reset is bound" 1 [llength [handlers $i msg reset]]
check "reset from a stranger does nothing" {0 0} [reset $i *]
check "reset from another user does nothing" {0 0} [reset $i bob]
check "reset from the owner reloads and sends one notice" {1 1} [reset $i alice]
check "the notice goes to the sender" 1 \
  [string match "NOTICE bot :*" [lindex [$i eval {set sent}] 0]]

# A cold boot loads the userfile before the bot has a server.
set cold [boot]
$cold eval {unset chanmodes; set chancalls {}}
$cold eval {eggdrop_userfile_loaded userfile-loaded}
check "no load step fails before the first server" {} [$cold eval {set logged}]
check "a private channel is invite-only before the first server" 1 \
  [expr {[lsearch -exact [$cold eval {set chancalls}] {set #secret +protectops +bitch +revenge +private chanmode +ntsi revenge-mode 3 ban-time 120}] >= 0}]
check "a private channel's invites are made before the first server" 4 \
  [llength [$cold eval {set invited}]]

set broken [boot]
$broken eval {proc eggdrop_prune_channels {} {error boom}}
$broken eval {eggdrop_userfile_loaded userfile-loaded}
check "a failing load step does not stop the later ones" 1 \
  [expr {[llength [$broken eval {set invited}]] > 0}]
check "a failing load step is logged" {{eggdrop_prune_channels failed: boom}} \
  [$broken eval {set logged}]

# The metrics each put-metric-data call of one heartbeat sends.
proc heartbeat {online present on_slot} {
  set i [boot]
  $i eval [list set ::server-online $online]
  $i eval [list set ::present $present]
  $i eval [list set ::on_slot $on_slot]
  $i eval {
    set ::eggdrop_nicks {naju zera}
    proc onchan {nick channel} {expr {$nick in $::present}}
    proc eggdrop_on_slot_server {} {return $::on_slot}
    set calls {}
    proc exec {args} {lappend ::calls $args}
    eggdrop_heartbeat 0 0 0 0 0
  }
  return [lmap call [$i eval {set calls}] {
    lmap datum [lrange $call [lsearch -exact $call --metric-data]+1 [lsearch -exact $call >]-1] {
      regexp {MetricName=(\w+)} $datum -> name
      regexp {Value=(\d+)} $datum -> value
      string cat $name = $value
    }
  }]
}

check "a healthy bot sends SiteUp alone" SiteUp=1 [heartbeat 100 {naju zera} 1]
check "a short group is sent" {{SiteUp=1 GroupSize=1}} [heartbeat 100 {naju} 1]
check "a bot off its slot server says so" {{SiteUp=1 OnSlotServer=0}} [heartbeat 100 {naju zera} 0]
check "both abnormal values go in the one call" {{SiteUp=1 GroupSize=0 OnSlotServer=0}} [heartbeat 100 {} 0]
check "a disconnected bot sends nothing" {} [heartbeat 0 {} 0]

if {$failures > 0} {
  exit 1
}
puts "ok"
