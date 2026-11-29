# Scenario runner ("flight simulator").
#
#   scenario.nu list
#   scenario.nu start <id>      inject the fault, show the task
#   scenario.nu verify <id>     check whether the cluster is healthy again
#   scenario.nu hint <id>
#   scenario.nu solution <id>   print the matching runbook
#
# A scenario is a directory scenarios/<id>/ with:
#   README.md  task; front matter with title, type, level, runbook and
#              optionally alert, the alerts monitoring should raise
#   break.nu   injects the fault (optional for pure drills)
#   verify.nu  exits 0 when the task is solved
#   hint.md    optional hint

use lab.nu

const SCENARIOS_DIR = "scenarios"

def scenarios-path []: nothing -> string { $lab.LAB_ROOT | path join $SCENARIOS_DIR }

def resolve [id: string]: nothing -> string {
    let matches = (
        ls (scenarios-path)
        | where type == "dir"
        | where {|entry| ($entry.name | path basename) starts-with $id }
        | sort-by name
    )
    if ($matches | is-empty) {
        error make {
            msg: $"unknown scenario: ($id)"
            label: {text: "no scenario starts with this", span: (metadata $id).span}
        }
    }
    $matches | first | get name
}

def readme-lines [scenario_path: string]: nothing -> list<string> {
    open --raw ($scenario_path | path join "README.md") | lines
}

# Index of the closing "---" of the front matter.
def front-matter-end []: list<string> -> int {
    enumerate | where item == "---" | get -o 1.index | default 0
}

def front-matter [scenario_path: string]: nothing -> record {
    let lines = (readme-lines $scenario_path)
    $lines
    | slice 1..(($lines | front-matter-end) - 1)
    | parse "{key}: {value}"
    | reduce --fold {} {|row, fields| $fields | insert $row.key $row.value }
}

# Alert names from the front matter field "alert", comma separated.
def expected-alerts [scenario_path: string]: nothing -> list<string> {
    front-matter $scenario_path
    | get -o alert
    | default ""
    | split row ","
    | each {|alert| $alert | str trim }
    | where {|alert| $alert != "" }
}

# File that holds the start time of a scenario run.
def started-file-path [name: string]: nothing -> string {
    lab data-dir | path join "scenarios" $"($name).started"
}

# Reports whether monitoring raised the expected alerts since the scenario
# started, and whether they have cleared. Informational only: whether the
# task is solved is up to verify.nu.
def report-alerts [scenario_path: string]: nothing -> nothing {
    let alerts = (expected-alerts $scenario_path)
    if ($alerts | is-empty) { return }
    let name = ($scenario_path | path basename)
    let started_file_path = (started-file-path $name)
    # Without a start time, look back six hours.
    let window_seconds = if ($started_file_path | path exists) {
        let started = (open --raw $started_file_path | str trim | into int)
        [((date now | format date "%s" | into int) - $started) 60] | math max
    } else { 6 * 3600 }

    for alert in $alerts {
        let seen = (lab prometheus-query $"max_over_time\(ALERTS{alertname=\"($alert)\"}[($window_seconds)s]\)")
        if $seen == null {
            lab info "Prometheus not reachable, alert check skipped (monitoring runs from the snapshot platform on)"
            return
        }
        let states = ($seen | get -o metric.alertstate | default [] | uniq)
        if "firing" in $states {
            lab pass $"monitoring raised ($alert)"
        } else if "pending" in $states {
            lab info $"($alert) was pending, the fault was fixed before it fired"
        } else {
            lab info $"monitoring did not raise ($alert) during the scenario"
        }
        let firing = (lab prometheus-query $"ALERTS{alertname=\"($alert)\",alertstate=\"firing\"}" | default [])
        if ($firing | is-empty) {
            lab pass $"($alert) is not firing"
        } else {
            lab info $"($alert) is still firing, it clears after the next rule evaluations"
        }
    }
}

def body [scenario_path: string]: nothing -> string {
    let lines = (readme-lines $scenario_path)
    $lines | skip (($lines | front-matter-end) + 1) | str join "\n"
}

# Lists all scenarios.
def main []: nothing -> nothing { main list }

# Lists all scenarios.
def "main list" []: nothing -> nothing {
    ls (scenarios-path)
    | where type == "dir"
    | sort-by name
    | each {|entry|
        let fields = (front-matter $entry.name)
        {
            id: ($entry.name | path basename)
            type: $fields.type
            level: $fields.level
            title: $fields.title
        }
    }
    | print
}

# Injects the fault of a scenario and shows the task.
def "main start" [
    id: string  # scenario id or its prefix, e.g. 01
]: nothing -> nothing {
    let scenario_path = (resolve $id)
    let name = ($scenario_path | path basename)
    lab info $"scenario ($name): (front-matter $scenario_path | get title)"
    let break_file_path = ($scenario_path | path join "break.nu")
    let started_file_path = (started-file-path $name)
    mkdir ($started_file_path | path dirname)
    date now | format date "%s" | save --force $started_file_path
    if ($break_file_path | path exists) {
        lab info "injecting fault"
        ^nu $break_file_path
    }
    print ""
    print (body $scenario_path)
    print ""
    let alerts = (expected-alerts $scenario_path)
    if ($alerts | is-not-empty) {
        lab info $"alerts arrive in ntfy: https://ntfy.k8s-flightsim.internal/k8s-flightsim-alerts"
    }
    lab info $"check your work: just verify ($name)"
}

# Checks whether a scenario is solved.
def "main verify" [
    id: string  # scenario id or its prefix
]: nothing -> nothing {
    let scenario_path = (resolve $id)
    let name = ($scenario_path | path basename)
    let solved = try {
        ^nu ($scenario_path | path join "verify.nu")
        true
    } catch { false }
    report-alerts $scenario_path
    if $solved {
        lab pass $"scenario ($name) solved"
    } else {
        lab fail $"scenario ($name) not solved yet"
        exit 1
    }
}

# Shows the hint of a scenario.
def "main hint" [
    id: string  # scenario id or its prefix
]: nothing -> nothing {
    let hint_file_path = (resolve $id | path join "hint.md")
    if ($hint_file_path | path exists) {
        print (open --raw $hint_file_path)
    } else {
        lab info "no hint for this scenario"
    }
}

# Shows the runbook with the solution of a scenario.
def "main solution" [
    id: string  # scenario id or its prefix
]: nothing -> nothing {
    let runbook_file = (front-matter (resolve $id) | get runbook)
    print (open --raw ($lab.LAB_ROOT | path join $runbook_file))
}
