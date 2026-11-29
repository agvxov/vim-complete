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
set script_dir  [file dirname [file normalize [info script]]]
set MAX_RESULTS 200

# --- Shared State
tsv::set shared words {}
tsv::set shared filtered_words ""
tsv::set shared ready 0
tsv::set shared query ""

# ---
set worker [thread::create]
thread::send $worker [list source [file join $script_dir swp-completion-cpp.tcl]]
thread::send $worker {
    package require Thread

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

    proc resolve_query {query max} {
        lassign [cpp::candidates_for_query $query] prefix words allow_empty
        return [filter_words $prefix $words $max $allow_empty]
    }

    proc background_work {action file max} {
        if {$action eq "load"} {
            cpp::load_tags $file
            tsv::set shared words [cpp::unbound_words]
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
}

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
