#!/usr/bin/tclsh

package require Thread
package require unix_sockets

# --- Configuration & CLI
if {$argc != 2} {
    puts "Usage: $argv0 <pid> <tags-file>"
    exit 1
}

set parent_pid [lindex $argv 0]
set input_file [lindex $argv 1]
set socket_path "/tmp/completion-server-$parent_pid.sock"
set MAX_RESULTS 200

# --- Shared State
tsv::set shared words {}
tsv::set shared filtered_words ""
tsv::set shared ready 0
tsv::set shared query ""

# ---
set worker [thread::create {
    package require Thread

    # Worker-private structured tag index
    set idx_unbound     {}
    set idx_var_types   [dict create]
    set idx_typedefs    [dict create]
    set idx_members     [dict create]
    set idx_inherits    [dict create]
    set idx_scopes      [dict create]
    set idx_short_scope [dict create]

    # --- Completion Generation
    proc filter_words_simple {query words} {
        set r {}
        foreach w $words {
            if {[string first $query $w] == 0} { lappend r $w }
        }
        return $r
    }

    proc filter_words_case_insensitive {query words} {
        set r {}
        set q_low [string tolower $query]
        foreach w $words {
            if {[string first $q_low [string tolower $w]] == 0} { lappend r $w }
        }
        return $r
    }

    proc filter_words_smart {query words} {
        # If any character is uppercase, use simple (case-sensitive)
        if {[string compare [string tolower $query] $query] != 0} {
            return [filter_words_simple $query $words]
        } else {
            return [filter_words_case_insensitive $query $words]
        }
    }

    proc filter_words {query words max allow_empty} {
        if {$query eq ""} {
            if {!$allow_empty} { return "" }
            set deduped [lsort -unique $words]
            return [join [lrange $deduped 0 [expr {$max - 1}]] " "]
        }

        # XXX Hardcoded to smart for now as requested
        set filtered [filter_words_smart $query $words]

        # XXX wastes ordering; might be relevant in the future
        set deduped [lsort -unique $filtered]

        return [join [lrange $deduped 0 [expr {$max - 1}]] " "]
    }

    # --- Type & Scope Normalization
    proc strip_template_args {s} {
        set out ""
        set depth 0
        set len [string length $s]
        for {set i 0} {$i < $len} {incr i} {
            set ch [string index $s $i]
            if {$ch eq "<"} {
                incr depth
            } elseif {$ch eq ">"} {
                if {$depth > 0} { incr depth -1 }
            } elseif {$depth == 0} {
                append out $ch
            }
        }
        return $out
    }

    proc normalize_type {raw} {
        if {$raw eq ""} { return "" }

        # Strip ctags typeref prefix: typeref:typename:... or typeref:struct:...
        if {[regexp {^(?:typename|struct|class|union|enum):(.*)$} $raw -> rest]} {
            set s $rest
        } else {
            set s $raw
        }

        # Remove array bounds [...] and function pointer tails (...)
        regsub -all {\[[^\]]*\]} $s " " s
        set s [strip_template_args $s]

        # Remove pointer/reference sigils and CV/storage/elaborated-type keywords
        regsub -all {[*&()]} $s " " s
        regsub -all {\m(const|volatile|restrict|__restrict|__restrict__|mutable|constexpr|typename|struct|class|union|enum|static|extern|inline|register|auto)\M} $s " " s
        regsub -all {\s+} $s " " s
        set s [string trim $s]
        regsub {^::} $s "" s

        return $s
    }

    proc short_name {qualified} {
        set pos [string last "::" $qualified]
        if {$pos != -1} {
            return [string range $qualified [expr {$pos + 2}] end]
        }
        return $qualified
    }

    proc is_noise_name {name} {
        if {$name eq ""} { return 1 }
        set c [string index $name 0]
        if {$c eq "!" || $c eq "_" || $c eq "~"} { return 1 }
        if {[string first "operator" $name] != -1} { return 1 }
        return 0
    }

    proc register_scope {scopes_var short_var scope} {
        upvar 1 $scopes_var scopes $short_var short_map
        if {$scope eq ""} { return }
        dict set scopes $scope 1
        set sn [short_name $scope]
        if {![dict exists $short_map $sn]} {
            dict set short_map $sn $scope
        }
    }

    proc load_tags {file} {
        global idx_unbound idx_var_types idx_typedefs idx_members idx_inherits idx_scopes idx_short_scope

        set unbound_dict  [dict create]
        set enum_entries  {}
        set scoped_enums  [dict create]
        set var_types     [dict create]
        set typedefs      [dict create]
        set members       [dict create]
        set inherits      [dict create]
        set scopes        [dict create]
        set short_scope   [dict create]

        # Unbound target kinds (exclude m; exclude l/z only if noise; exclude class/struct-scoped f/p)
        set unbound_kinds "vfptsceugdxnlz"

        if {![catch {open $file r} f]} {
            while {[gets $f line] >= 0} {
                if {[string index $line 0] eq "!"} { continue }

                # Find end of Ex pattern ;" so tabs inside regex patterns cannot corrupt columns
                set sep [string first ";\"\t" $line]
                if {$sep == -1} { continue }

                set head [string range $line 0 [expr {$sep - 1}]]
                set tab1 [string first "\t" $head]
                if {$tab1 == -1} { continue }
                set name [string range $head 0 [expr {$tab1 - 1}]]
                set pattern [string range $head [expr {$tab1 + 1}] end]
                set tab2 [string first "\t" $pattern]
                if {$tab2 != -1} {
                    set pattern [string range $pattern [expr {$tab2 + 1}] end]
                }

                set ext [split [string range $line [expr {$sep + 3}] end] "\t"]
                if {[llength $ext] < 1} { continue }

                set kind [lindex $ext 0]
                set scope_kind ""
                set scope_name ""
                set typeref ""
                set inh_raw ""
                set props_raw ""
                set has_props 0

                foreach field [lrange $ext 1 end] {
                    if {[string match "typeref:*" $field]} {
                        set typeref [string range $field 8 end]
                    } elseif {[string match "inherits:*" $field]} {
                        set inh_raw [string range $field 9 end]
                    } elseif {[string match "properties:*" $field]} {
                        set props_raw [string range $field 11 end]
                        set has_props 1
                    } elseif {[regexp {^(struct|class|union|namespace|enum|function):(.*)$} $field -> sk sn]} {
                        set scope_kind $sk
                        set scope_name $sn
                    }
                }

                set prop_list [split $props_raw ","]
                set full_name [expr {($scope_name ne "" && $scope_kind ne "function") ? "${scope_name}::${name}" : $name}]
                set norm_type [normalize_type $typeref]

                # Track scopes (structs, classes, unions, namespaces, enums — including __anon for typedefs)
                if {$kind in {s c u n g}} {
                    register_scope scopes short_scope $full_name
                }
                if {$kind eq "g" && ("scopedenum" in $prop_list || [regexp {\menum\s+(class|struct)\s+} $pattern])} {
                    dict set scoped_enums $full_name 1
                }
                if {$scope_kind in {s c u n g struct class union namespace enum} && $scope_name ne ""} {
                    register_scope scopes short_scope $scope_name
                }

                # Track inheritance
                if {$inh_raw ne "" && $kind in {s c}} {
                    set base_list {}
                    foreach b [split [strip_template_args $inh_raw] ","] {
                        set nb [normalize_type $b]
                        if {$nb ne ""} { lappend base_list $nb }
                    }
                    if {[llength $base_list] > 0} {
                        dict set inherits $full_name $base_list
                    }
                }

                # Track typedef / using aliases (first definition wins)
                if {$kind eq "t" && $norm_type ne ""} {
                    if {![dict exists $typedefs $full_name]} {
                        dict set typedefs $full_name $norm_type
                    }
                    if {![dict exists $typedefs $name]} {
                        dict set typedefs $name $norm_type
                    }
                }

                # Track variable / parameter types (first definition wins)
                if {$kind in {v x l z} && $norm_type ne "" && ![is_noise_name $name]} {
                    if {$scope_kind ni {struct class union}} {
                        if {![dict exists $var_types $name]} {
                            dict set var_types $name $norm_type
                        }
                        if {$scope_kind eq "namespace" && ![dict exists $var_types $full_name]} {
                            dict set var_types $full_name $norm_type
                        }
                    }
                }

                # Track scoped members (fields, methods, enumerators, namespace items, nested types)
                if {$scope_kind in {struct class union namespace enum} && $scope_name ne "" && ![is_noise_name $name]} {
                    if {$has_props} {
                        set is_static [expr {"static" in $prop_list}]
                    } else {
                        set is_static [expr {$scope_kind in {struct class union} && [regexp "(?:^|\[\{;\\s\])static\\s+\[^;\{\]*\\m[string map {* \\* . \\.} $name]\\M" $pattern]}]
                    }
                    dict lappend members $scope_name [list $name $kind $norm_type $full_name $scope_kind $is_static]
                }

                # Track unbound completions
                if {![is_noise_name $name] && [string first $kind $unbound_kinds] != -1} {
                    # Exclude struct/class/union members & methods from global completion
                    if {$scope_kind in {struct class union}} {
                        continue
                    }
                    if {$kind eq "e"} {
                        lappend enum_entries [list $name $scope_name $pattern]
                        continue
                    }
                    dict set unbound_dict $name 1
                }
            }
            close $f
        }

        foreach ee $enum_entries {
            lassign $ee ename escope epat
            if {$escope ne "" && [dict exists $scoped_enums $escope]} {
                continue
            }
            if {[regexp {\menum\s+(class|struct)\M} $epat]} {
                continue
            }
            dict set unbound_dict $ename 1
        }

        set idx_unbound     [dict keys $unbound_dict]
        set idx_var_types   $var_types
        set idx_typedefs    $typedefs
        set idx_members     $members
        set idx_inherits    $inherits
        set idx_scopes      $scopes
        set idx_short_scope $short_scope
    }

    # --- Scoped Resolution
    proc resolve_scope_name {type_name} {
        global idx_typedefs idx_scopes idx_short_scope

        set cur $type_name
        set visited [dict create]

        # Unwrap typedefs transitively with cycle protection
        while {$cur ne "" && ![dict exists $visited $cur]} {
            dict set visited $cur 1
            if {[dict exists $idx_typedefs $cur]} {
                set cur [dict get $idx_typedefs $cur]
                continue
            }
            set sn [short_name $cur]
            if {$sn ne $cur && [dict exists $idx_typedefs $sn]} {
                set cur [dict get $idx_typedefs $sn]
                continue
            }
            break
        }

        if {$cur eq ""} { return "" }
        if {[dict exists $idx_scopes $cur]} { return $cur }
        if {[dict exists $idx_short_scope $cur]} { return [dict get $idx_short_scope $cur] }
        set sn [short_name $cur]
        if {[dict exists $idx_short_scope $sn]} { return [dict get $idx_short_scope $sn] }
        return ""
    }

    proc resolve_base_in_context {child_scope base_raw} {
        global idx_scopes

        # Try qualifying base relative to enclosing namespace(s) of child_scope
        set prefix $child_scope
        while {[set pos [string last "::" $prefix]] != -1} {
            set prefix [string range $prefix 0 [expr {$pos - 1}]]
            set cand "${prefix}::${base_raw}"
            set resolved [resolve_scope_name $cand]
            if {$resolved ne ""} { return $resolved }
        }
        return [resolve_scope_name $base_raw]
    }

    proc collect_scope_entries {scope visited_var} {
        global idx_members idx_inherits
        upvar 1 $visited_var visited

        if {$scope eq "" || [dict exists $visited $scope]} { return {} }
        dict set visited $scope 1

        set result {}
        if {[dict exists $idx_members $scope]} {
            lappend result {*}[dict get $idx_members $scope]
        }
        if {[dict exists $idx_inherits $scope]} {
            foreach base_raw [dict get $idx_inherits $scope] {
                set base_scope [resolve_base_in_context $scope $base_raw]
                if {$base_scope ne ""} {
                    lappend result {*}[collect_scope_entries $base_scope visited]
                }
            }
        }
        return $result
    }

    proc parse_access_chain {query} {
        # Returns [list $is_scoped $tokens $ops $prefix]
        # Matches chains like: a.b->c, ns::Cls::m, obj.
        set tokens {}
        set ops {}
        set rest $query

        while {[regexp {^([A-Za-z_][A-Za-z0-9_]*)(->|::|\.)(.*)$} $rest -> tok op tail]} {
            lappend tokens $tok
            lappend ops $op
            set rest $tail
        }

        if {[llength $tokens] == 0} {
            return [list 0 {} {} $query]
        }
        if {![regexp {^[A-Za-z0-9_]*$} $rest]} {
            return [list 1 {} {} ""]
        }
        return [list 1 $tokens $ops $rest]
    }

    proc resolve_query {query max} {
        global idx_unbound idx_var_types

        lassign [parse_access_chain $query] is_scoped tokens ops member_prefix

        if {!$is_scoped} {
            return [filter_words $query $idx_unbound $max 0]
        }
        if {[llength $tokens] == 0} {
            return ""
        }

        set first_tok [lindex $tokens 0]
        set first_op  [lindex $ops 0]

        if {$first_op eq "::"} {
            set cur_scope [resolve_scope_name $first_tok]
        } else {
            if {![dict exists $idx_var_types $first_tok]} {
                return ""
            }
            set cur_scope [resolve_scope_name [dict get $idx_var_types $first_tok]]
        }

        if {$cur_scope eq ""} {
            return ""
        }

        # Walk intermediate hops (tokens 1 .. N-1)
        set n [llength $tokens]
        for {set i 1} {$i < $n} {incr i} {
            set tok     [lindex $tokens $i]
            set next_op [lindex $ops $i]
            set visited [dict create]
            set entries [collect_scope_entries $cur_scope visited]

            set next_scope ""
            foreach entry $entries {
                lassign $entry ename ekind etype efull escope_kind eis_static
                if {$ename ne $tok} { continue }

                if {$next_op eq "::"} {
                    if {$ekind in {n s c u g}} {
                        set next_scope [resolve_scope_name $efull]
                    } elseif {$ekind eq "t" && $etype ne ""} {
                        set next_scope [resolve_scope_name $etype]
                    }
                } else {
                    if {$ekind in {m v x} && $etype ne ""} {
                        set next_scope [resolve_scope_name $etype]
                    }
                }
                if {$next_scope ne ""} { break }
            }

            if {$next_scope eq ""} {
                return ""
            }
            set cur_scope $next_scope
        }

        # Collect candidate member names at final scope
        set last_op [lindex $ops end]
        set visited [dict create]
        set entries [collect_scope_entries $cur_scope visited]
        set names {}

        foreach entry $entries {
            lassign $entry ename ekind etype efull escope_kind eis_static
            if {$last_op eq "::"} {
                # :: completes namespace symbols, nested types, enum values, and static class/struct members
                if {$escope_kind in {struct class union}} {
                    if {$ekind in {s c u g t e n} || $eis_static} {
                        lappend names $ename
                    }
                } else {
                    lappend names $ename
                }
            } else {
                # . and -> complete fields and methods, not nested typedefs/structs/enums
                if {$ekind in {m f p}} {
                    lappend names $ename
                }
            }
        }

        return [filter_words $member_prefix $names $max 1]
    }

    proc background_work {action file max} {
        global idx_unbound
        if {$action eq "load"} {
            load_tags $file
            tsv::set shared words $idx_unbound
            set q [tsv::get shared query]
            if {$q ne ""} {
                set f [resolve_query $q $max]
                tsv::set shared filtered_words $f
            }
            tsv::set shared ready 1
        } elseif {$action eq "filter"} {
            set q [tsv::get shared query]
            set f [resolve_query $q $max]
            tsv::set shared filtered_words $f
            tsv::set shared ready 1
        }
    }

    thread::wait
}]

# --- Server Logic (Main Thread)
proc handle_client {sock} {
    fconfigure $sock -blocking 0 -buffering line -translation lf
    fileevent $sock readable [list process_input $sock]
}

proc process_input {sock} {
    global worker input_file MAX_RESULTS
    if {[eof $sock] || [catch {gets $sock line}]} {
        close $sock
        return
    }
    
    set line [string trim $line]
    if {$line eq ""} return
    
    set prefix [string index $line 0]
    set arg [string trim [string range $line 1 end]]

    switch -exact -- $prefix {
        "?" { # Conf
            if {[tsv::get shared query] ne $arg} {
                tsv::set shared query $arg
                tsv::set shared filtered_words ""
                tsv::set shared ready 0
                thread::send -async $worker [list background_work filter $input_file $MAX_RESULTS]
            }
        }
        "<" { # Bump
            tsv::set shared words {}
            tsv::set shared filtered_words ""
            tsv::set shared ready 0
            thread::send -async $worker [list background_work load $input_file $MAX_RESULTS]
        }
        "=" { # Poll
            if {[tsv::get shared ready]} {
                puts $sock "> [tsv::get shared filtered_words]"
            } else {
                puts $sock "- "
            }
        }
        "*" { # Debug All
            puts $sock "> [join [tsv::get shared words] " "]"
        }
        "#" { # Debug Filtered
            puts $sock "> [tsv::get shared filtered_words]"
        }
    }
}

proc check_parent {pid} {
    global socket_path
    if {![file exists "/proc/$pid"]} {
        file delete -force $socket_path
        exit 0
    }
    after 1000 [list check_parent $pid]
}

# --- Initialization
file delete -force $socket_path

unix_sockets::listen $socket_path handle_client

thread::send -async $worker [list background_work load $input_file $MAX_RESULTS]
check_parent $parent_pid

vwait forever
