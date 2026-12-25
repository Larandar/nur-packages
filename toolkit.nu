# Repository maintenance: `overlay use --prefix toolkit.nu; toolkit update`.

const root = path self | path dirname

# nixtamal's lock encodes an input's kind as the first element of `kd`.
const archive_kind = 1

# Set by the `bash -c` that dumps the environment, not by the shell.
const dump_artifacts = [_ SHLVL PWD OLDPWD]

# Load the environment of each Nix shell into the caller's scope; later shells take precedence.
#
# `nix develop` decides what carries over, then only changed variables load. Names starting with
# a lowercase letter or `__` are derivation attributes and are dropped.
def --env with-nix-shell [
  ...installables: string # Flake installables evaluating to a shell, such as `.#nixtamal.devShell`
]: nothing -> nothing {
    for installable in $installables {
        # A file, not stdout, so shellHook output cannot corrupt the dump.
        let dump = mktemp --tmpdir with-nix-shell.XXXXXX
        try {
            ^nix develop $installable --command bash -c 'env -0 > "$0"' $dump
        } catch {|err|
            rm --force $dump
            error make {msg: $"($installable): ($err.msg)"}
        }
        let changed = open --raw $dump
        | split row (char nul)
        | compact --empty
        | parse --regex '(?s)^(?<name>[^=]+)=(?<value>.*)$'
        | where name not-in $dump_artifacts and name !~ '^([a-z]|__)'
        | where {|var| ($env | get --optional $var.name | env-string) != $var.value }
        rm $dump
        $changed
        | where name != PATH
        | reduce --fold {} {|var, acc| $acc | insert $var.name $var.value }
        | load-env
        let path = $changed | where name == PATH | get --optional 0.value
        if $path != null { $env.PATH = $path | split row (char esep) }
    }
}

# An environment value as an external process receives it.
def env-string []: any -> any {
    let value = $in
    if ($value | describe) =~ '^list' {
        $value | str join (char esep)
    } else {
        $value
    }
}

# Load the repository tooling (`default.devShell`), then the `devShell` of each named package, into the caller's scope.
export alias load-shell = do --env {|...packages: string|
  with-nix-shell $"($root)#default.devShell" ...($packages | each {|package| $"($root)#($package).devShell" })
}

use nix/github.nu

# Make a CI checkout able to plan, verify and publish: full history, branches and tags from `origin`, a colocated jj
# repository tracking them, and a CI identity. The checkout's token pushes.
export def ci-prepare []: nothing -> nothing {
    cd $root
    let shallow = (^git rev-parse --is-shallow-repository | str trim) == "true"
    ^git fetch --tags ...(if $shallow { [--unshallow] } else { [] }) origin "+refs/heads/*:refs/remotes/origin/*"
    if not ($"($root)/.jj" | path exists) { ^jj git init --colocate }
    ^jj config set --repo user.name ($env.NUR_CI_NAME? | default "nur-packages CI" | to json --raw)
    ^jj config set --repo user.email ($env.NUR_CI_EMAIL? | default "ci@nur-packages.invalid" | to json --raw)
    # `<name>@origin`, not `--remote`: the flag exists only in newer jj.
    let remote = ^git for-each-ref "--format=%(refname:lstrip=3)" refs/remotes/origin | lines | where {|b| $b != "HEAD" }
    if ($remote | is-not-empty) { ^jj bookmark track ...($remote | each {|b| $"($b)@origin" }) }
    ^jj new main
}

# Publishing needs `GH_TOKEN`, a token that may push and open pull requests; without it, `--publish` runs stay local.
def publishable []: nothing -> bool {
    ($env.GH_TOKEN? | default "" | str trim) != ""
}

def publishing [requested: bool]: nothing -> bool {
    if $requested and not (publishable) { print "GH_TOKEN is not set: building locally, publishing nothing." }
    $requested and (publishable)
}

# Open a pull request from the pushed `branch` into `main`, or bring the open one up to date.
def open-pull [branch: string, title: string, body: string]: nothing -> nothing {
    github open-or-update $branch main $title $body | ignore
}

# Close the open pull requests from each branch into `main` as landed there.
def settle-pulls [...branches: string]: nothing -> nothing {
    let commit = commit-of main
    for branch in $branches { github settle $branch main $commit }
}

# The work the pins call for, found without building: `release` (a release package's upstream tagged a newer
# release), `nightly` (its default branch moved past the nightly branch) and `update` (an input `main` owns is
# stale: nixpkgs, tooling, packages without releases such as the Nushell plugins).
@example "List every job" { toolkit jobs }
@example "List engram's jobs" { toolkit jobs engram }
export def jobs [
  ...names: string # Packages or inputs to consider; all of them when omitted
  --kind: string # Only `release`, `nightly` or `update` jobs
]: nothing -> table {
    cd $root
    load-shell
    let stale = ^nixtamal list-stale --color never | lines | where $it != "" | parse '{name}: {fresh}'
    let released = release-packages
    let owned = owned-inputs
    let releases = $stale | where name in $released | each {|row| {kind: release, name: $row.name, to: $row.fresh} }
    let updates = $stale | where name in $owned | each {|row| {kind: update, name: $row.name, to: $row.fresh} }
    let nightlies = $released | each {|package|
        let source = upstream $package
        if $source.branch != null {
            let head = branch-head $"($source.repository).git" $source.branch
            if (nightly-rev $package) != $head { {kind: nightly, name: $package, to: $head} }
        }
    } | compact
    $releases ++ $nightlies ++ $updates
    | where {|job| ($names | is-empty) or $job.name in $names }
    | where {|job| $kind == null or $job.kind == $kind }
}

# Inputs `main` owns: everything but release packages and their companions.
def owned-inputs []: nothing -> list<string> {
    let released = release-packages | each {|package| [$package] ++ (companions $package) } | flatten
    open $"($root)/nix/tamal/lock.json" | get i | columns | where $it not-in $released
}

# The upstream revision `<package>/nightly` pins, or null without a nightly branch.
def nightly-rev [package: string]: nothing -> any {
    let branch = $"($package)/nightly"
    if not (has-bookmark $branch) { return null }
    ^jj file show --revision $branch nix/tamal/lock.json | from json | get i | get $package | get kd | get 1 | get lr?
}

def candidate-branch [job: record]: nothing -> string {
    $"ci/($job.kind)/($job.name)"
}

# Prepare a candidate for each job on `ci/<kind>/<name>`: the pin move, built on what it changes (the nightly branch,
# or `main`), with nothing built yet; `toolkit verify` builds, repairs and advances it. With `--publish`, push the
# candidates (their pushes start CI's verify runs) and open or update the release and update pull requests.
@example "Prepare every job locally" { toolkit plan }
@example "CI's scheduled planner" { toolkit plan --publish }
export def plan [
  ...names: string # Packages or inputs to consider; all of them when omitted
  --kind: string # Only `release`, `nightly` or `update` jobs
  --publish # Push the candidates and open their pull requests
]: nothing -> list<string> {
    cd $root
    assert-on-main
    let publish = publishing $publish
    let found = jobs ...$names --kind $kind
    print ($found | table)
    $found | each {|job|
        let prepared = match $job.kind {
            nightly => (prepare-nightly $job.name)
            release => (prepare-release $job.name)
            update => (prepare-update $job.name)
        }
        let candidate = candidate-branch $job
        if $prepared {
            ^jj bookmark set $candidate --revision @ --allow-backwards
            if $publish {
                ^git push --force origin $"refs/heads/($candidate):refs/heads/($candidate)"
                if $job.kind != nightly {
                    let message = ^jj log --no-graph --revisions $candidate --template description | str trim
                    open-pull $candidate ($message | lines | first) $message
                }
            }
        }
        ^jj new main
        if $prepared { $candidate }
    } | compact
}

# A nightly candidate: one commit on `<package>/nightly` moving the pin to upstream's default branch head. When `main`
# moved since the branch's last commit, the commit merges it: its tree is `main` plus the package's directory,
# manifest block and lock entry, so the lock never conflicts. The first nightly cuts the branch from `main`.
def prepare-nightly [package: string]: nothing -> bool {
    let branch = $"($package)/nightly"
    let source = upstream $package
    let merged = (has-bookmark $branch) and ((^jj log --no-graph --revisions $"main & ::($branch)" --template '"x"' | str trim) == "")
    if (has-bookmark $branch) {
        if $merged {
            ^jj new $branch main
            ^jj restore --from main
            transplant $package $branch
        } else {
            ^jj new $branch
        }
        load-shell
        ^nixtamal refresh --no-tui $package
    } else {
        ^jj new main
        replace-block $package [
            $"\t($package) {"
            "\t\tgit fetch-time=eval {"
            $"\t\t\trepository \"($source.repository).git\""
            $"\t\t\tbranch ($source.branch)"
            "\t\t}"
            "\t}"
        ]
        load-shell
        ^nixtamal lock --force --no-tui $package
    }
    refresh-companions $package
    ^jj describe --message (nightly-message $package $merged)
    true
}

# A release candidate: one commit on `main` carrying the nightly's state with the input back on the release archive
# at the newest tag, described with the upstream release notes.
def prepare-release [package: string]: nothing -> bool {
    let branch = $"($package)/nightly"
    let current = pinned $package
    let repository = (upstream $package).repository
    let archive = open --raw $"($root)/nix/tamal/manifest.kdl" | input-block $package
    let nightly = if (has-bookmark $branch) { commit-of $branch } else { null }
    ^jj new main
    if $nightly != null { transplant $package $branch }
    replace-block $package $archive
    set-lock-entry $package $current
    load-shell
    ^nixtamal lock --force --no-tui $package
    refresh-companions $package
    ^jj describe --message (release-message $package $repository (pinned $package).fv $nightly)
    true
}

# An update candidate: one commit on `main` refreshing input `name`; false when only its recorded fresh value moved.
def prepare-update [name: string]: nothing -> bool {
    let before = pinned $name | reject --optional fv
    ^jj new main
    load-shell
    ^nixtamal refresh --no-tui $name
    if ((pinned $name | reject --optional fv) == $before) {
        ^jj abandon @
        return false
    }
    ^jj describe --message $"Update ($name)"
    true
}

# Build, test and repair each candidate (`check --fix`, generated Cargo locks), folding repairs into it. A green nightly
# candidate advances `<package>/nightly`; a green release or update lands on `main` as one commit and is tagged.
# With `--publish`, push what moved, keep the pull requests current, and settle the landed ones as merged.
@example "Verify every local candidate" { toolkit verify }
@example "CI's run for one pushed candidate" { toolkit verify --publish ci/release/engram }
export def verify [
  ...candidates: string # Candidate branches `ci/<kind>/<name>`; every local one when omitted
  --publish # Push the results and update pull requests
]: nothing -> nothing {
    cd $root
    assert-on-main
    let publish = publishing $publish
    let candidates = if ($candidates | is-empty) {
        ^jj bookmark list --template 'name ++ "\n"' | lines | where $it starts-with "ci/" | uniq
    } else { $candidates }
    for candidate in $candidates {
        let job = $candidate | parse 'ci/{kind}/{name}' | first
        ^jj new $candidate
        check-candidate $job
        ^jj squash
        if $job.kind == nightly {
            advance-nightly $job.name $candidate $publish
        } else {
            land $job $candidate $publish
        }
        ^jj bookmark delete $candidate
        if $publish { ^git push origin $":refs/heads/($candidate)" }
        ^jj new main
    }
}

# Repair a candidate `verify` failed on. First, automatically: drop what the failure names as no longer applying (a
# patch whose hunks fail, an ast-grep rule that matches nothing) and verify again, landing or advancing it as any
# green candidate. If that is not enough, push the candidate as `repair/<kind>/<name>` with a draft `WIP:` pull
# request carrying the failure and have Copilot propose a patch on it, verified locally: when it passes, the pull
# request leaves draft and drops its `WIP:` for review; otherwise it stays a WIP. Either way the outcome is a warning,
# not a failure: the pull request is what asks for attention. A repair pull request already ready for review is left
# alone: it waits for review, not for another patch.
@example "CI's run after a failed verify" { toolkit repair --publish ci/update/nu-plugin-mongo verify.log }
export def repair [
  candidate: string # The failed candidate branch `ci/<kind>/<name>`
  log: path # The failed verify run's output
  --publish # Land the automatic repair, push Copilot's and keep its pull request current
]: nothing -> nothing {
    cd $root
    let job = $candidate | parse 'ci/{kind}/{name}' | first
    let output = open --raw $log | ansi strip
    let failure = $output | lines | last 300 | str join "\n"
    # `verify` deletes the candidate's bookmark when it passes; every attempt starts again from this commit.
    let original = commit-of $candidate

    ^jj new $original
    let dropped = drop-stale $job $output
    let tried = if ($dropped | is-empty) {
        ^jj abandon @
        null
    } else {
        let message = ^jj log --no-graph --revisions $original --template description | str trim
        ^jj describe --message $"($message)\n\nDropped as no longer applying: ($dropped | str join ', ')."
        ^jj bookmark set $candidate --revision @ --allow-backwards
        ^jj new main
        let result = try {
            verify --publish=$publish $candidate
            null
        } catch {|err| $err.msg }
        if $result == null {
            print $"($candidate): dropping ($dropped | str join ', ') repaired it."
            return
        }
        ^jj new main
        $"Dropping ($dropped | each {|file| $"`($file)`" } | str join ', ') was tried first, and verify still failed: ($result)"
    }

    let publish = publishing $publish
    let branch = $"repair/($job.kind)/($job.name)"
    let target = if $job.kind == nightly and (has-bookmark $"($job.name)/nightly") { $"($job.name)/nightly" } else { "main" }
    let subject = ^jj log --no-graph --revisions $original --template 'description.first_line()' | str trim
    let title = $"($subject): repair"
    if $publish and (github has-ready $branch $target) {
        print $"($branch): a repair is already ready for review; leaving it."
        return
    }
    let status = [$tried "Copilot is proposing a patch."] | compact | str join " "
    if $publish { ^git push --force origin $"($original):refs/heads/($branch)" }
    let number = if $publish { github open-wip $branch $target $title (repair-body $candidate $failure $status) }

    ^jj new $original
    propose-patch $job $candidate $failure $tried
    if (^jj diff --summary | str trim) == "" {
        if $publish { ^gh pr edit $number --body (repair-body $candidate $failure ([$tried "Copilot proposed no patch."] | compact | str join " ")) | ignore }
        ^jj abandon @
        ^jj new main
        warn $"($candidate): no patch passes verify; the WIP pull request waits for one."
        return
    }
    ^jj describe --message $"($title)\n\nProposed by Copilot after verify failed on ($candidate)."
    let patched = commit-of @
    if $publish { ^git push --force origin $"($patched):refs/heads/($branch)" }
    let result = verify-patched $candidate $patched
    if $result == null {
        if $publish {
            ^gh pr edit $number --body (repair-body $candidate $failure "Copilot's patch passes verify; review it.") | ignore
            github mark-ready $number $title
        }
        print $"($branch): Copilot's patch passes verify."
    } else {
        if $publish {
            ^gh pr edit $number --body (repair-body $candidate $failure $"Copilot's patch still fails verify: ($result)") | ignore
        }
        warn $"($candidate): Copilot's patch still fails verify: ($result)"
    }
}

# Verify `patched` as `candidate` here, publishing nothing: landing is still the reviewer's call. Null when it passes,
# otherwise why it did not.
def verify-patched [candidate: string, patched: string]: nothing -> any {
    ^jj bookmark set $candidate --revision $patched --allow-backwards
    ^jj new main
    try {
        with-env {GH_TOKEN: ""} { verify $candidate }
        null
    } catch {|err| $err.msg }
}

# Delete from the working copy what `output` names as no longer applying to a package `job` builds: a patch under
# its `patches/` whose hunks fail or are already applied, with the lines of its Nix files that name it, and an
# ast-grep rule under its `rules/` that matched nothing. Returns the deleted files.
def drop-stale [job: record, output: string]: nothing -> list<string> {
    let packages = affected $job | where {|package| ($"($root)/pkgs/($package)" | path exists) }
    let lines = $output | lines
    let rules = $lines | parse --regex 'ast-grep rule (?<file>[^ ]+\.yml) matched nothing' | get file | uniq
    let patches = stale-patches $lines
    let found = $packages | each {|package|
        let dir = $"pkgs/($package)"
        let rule_files = $rules | each {|file| $"($dir)/rules/($file)" } | where {|file| ($"($root)/($file)" | path exists) }
        let patch_files = $patches | each {|name| glob $"($root)/($dir)/**/patches/($name)" } | flatten
        | each {|file| $file | path relative-to $root }
        {dir: $dir, rules: $rule_files, patches: $patch_files}
    }
    for package in $found {
        for file in $package.rules {
            rm $"($root)/($file)"
            let rules_dir = $"($root)/($file | path dirname)"
            if (ls $rules_dir | is-empty) { rm $rules_dir }
        }
        for file in $package.patches {
            rm $"($root)/($file)"
            let name = $file | path basename
            mut options = []
            for nix in (glob $"($root)/($package.dir)/**/*.nix") {
                let before = open --raw $nix | lines
                let named = $before | where {|line| $line | str contains $"patches/($name)" }
                # An opt-in patch (`<option> = ./patches/<name>;`) is also named where callers enable it.
                $options = $options ++ ($named | parse --regex '^\s*(?<option>[\w-]+)\s*=' | get option)
                if ($named | is-not-empty) {
                    $before | where {|line| $line not-in $named } | str join "\n" | $"($in)\n" | save --force --raw $nix
                }
            }
            for option in ($options | uniq) {
                for nix in (glob $"($root)/**/*.nix" --exclude [**/.jj/** **/.git/**]) {
                    let before = open --raw $nix
                    let after = $before | str replace --all --regex ('\s*"' + $option + '"(?=[^\n]*\])') ""
                    | str replace --all --regex 'enabledPatches = \[\s*\];' "enabledPatches = [];"
                    if $after != $before { $after | save --force --raw $nix }
                }
            }
        }
    }
    $found | each {|package| $package.rules ++ $package.patches } | flatten
}

# The patches a build log shows failing to apply: `applying patch /nix/store/<hash>-<name>` followed, before the next
# patch, by a failed hunk, a missing file, or a patch already applied.
def stale-patches [lines: list<string>]: nothing -> list<string> {
    $lines | reduce --fold {current: null, stale: []} {|line, state|
        let applying = $line | parse --regex 'applying patch /nix/store/[0-9a-z]{32}-(?<name>\S+)'
        if ($applying | is-not-empty) {
            $state | upsert current ($applying | first | get name)
        } else if $state.current != null and ($line =~ 'FAILED|can.t find file to patch|Reversed \(or previously applied\) patch detected') {
            $state | upsert stale ($state.stale | append $state.current)
        } else {
            $state
        }
    } | get stale | uniq
}

# A warning: an annotation on a GitHub Actions run, standard error elsewhere.
def warn [message: string]: nothing -> nothing {
    if ($env.GITHUB_ACTIONS? | default "") == "true" {
        print $"::warning title=repair::($message | str replace --all "%" "%25" | str replace --all "\n" "%0A")"
    } else {
        print --stderr $"Warning: ($message)"
    }
}

def repair-body [candidate: string, failure: string, status: string]: nothing -> string {
    [
        $"`toolkit verify` failed on `($candidate)`. ($status)"
        ""
        "<details><summary>Verify output (last 300 lines)</summary>"
        ""
        "```"
        ($failure | str substring 0..60000)
        "```"
        "</details>"
    ] | str join "\n"
}

# Have the Copilot CLI edit the working copy to repair `job`, given the failure. It gets the repository's own
# commands and no GitHub token beyond its Copilot one, so it can build and edit but not push.
def propose-patch [job: record, candidate: string, failure: string, tried: any]: nothing -> nothing {
    if ($env.COPILOT_GITHUB_TOKEN? | default "" | str trim) == "" {
        warn "COPILOT_GITHUB_TOKEN is not set: no patch proposed."
        return
    }
    let packages = affected $job | str join " "
    let prompt = [
        $"This is the nur-packages repository. Its CI candidate `($candidate)` failed `toolkit verify`."
        "Read AGENTS.md first and follow it. Propose the smallest patch that makes the candidate build."
        "Edit only files under pkgs/, or the manifest block of the affected input in nix/tamal/manifest.kdl."
        "Never edit nix/tamal/lock.json, nix/tamal/default.nix or darcs_context/: nixtamal rewrites them."
        "A Nushell plugin's ast-grep rule that matches nothing means upstream made the change: delete the rule."
        "A patch that no longer applies is rebased on the new upstream source, or deleted if upstream has it."
        $"Rebuild with: nu --no-config-file -c 'overlay use --prefix toolkit.nu; toolkit check --fix ($packages)'"
        "Do not commit, push or open pull requests; leave the changes in the working tree."
        ...(if $tried != null { ["" $tried] } else { [] })
        ""
        "The failure:"
        "```"
        $failure
        "```"
    ] | str join "\n"
    let tools = [
        write "shell(nix:*)" "shell(nu:*)" "shell(ast-grep:*)" "shell(jj diff:*)" "shell(jj status)"
        "shell(cat:*)" "shell(ls:*)" "shell(grep:*)" "shell(find:*)" "shell(diff:*)" "shell(patch:*)"
    ] | each {|tool| [--allow-tool $tool] } | flatten
    let ran = do {
        hide-env --ignore-errors GH_TOKEN GITHUB_TOKEN
        ^timeout 45m copilot -p $prompt -s ...$tools | complete
    }
    print $ran.stdout
    if $ran.exit_code != 0 { warn $"copilot exited ($ran.exit_code): ($ran.stderr | str trim)" }
}

def check-candidate [job: record]: nothing -> nothing {
    let packages = affected $job
    for package in $packages { migrate-lock $package }
    let locked = $packages | where $it in (locked-crates)
    # cargo-lock builds .src, so its release tag must already match the pin before check --fix runs.
    for package in $locked {
        let file = $"pkgs/($package)/lock.nix"
        let input = open $"($root)/nix/tamal/lock.json" | get i | get --optional $package
        if $input != null and $input.kd.0 == $archive_kind {
            read-lock $file | upsert tag $input.fv | save-lock $file
        }
    }
    if ($locked | is-not-empty) { cargo-lock ...$locked }
    if ($packages | is-not-empty) { check --fix ...$packages }
    # A nixtamal that moved may read a newer schema: bring the manifest and lock to it with the candidate's own.
    load-shell
    ^nixtamal upgrade --quiet
}

# The packages a job's candidate must build: the package itself, or for an update the package its input feeds, and
# every package when nixpkgs moves.
def affected [job: record]: nothing -> list<string> {
    if $job.kind != update { return [$job.name] }
    # The repository tooling (`default.devShell`) runs the patched nixtamal on nixpkgs.
    if $job.name == nixpkgs { return ((lock-packages) ++ [nixtamal default]) }
    if $job.name == nixtamal { return [nixtamal default] }
    # iets, which `check` builds with, is repository tooling too.
    if $job.name == iets { return [default] }
    if $job.name == home-manager { return [waterfox] }
    if $job.name == nix-darwin { return [waterfox searchwala-calf] }
    let attributes = ^nix eval --json --impure --expr "builtins.attrNames (import ./. {})" | from json
    if $job.name in $attributes { [$job.name] } else { [] }
}

def advance-nightly [package: string, candidate: string, publish: bool]: nothing -> nothing {
    let branch = $"($package)/nightly"
    ^jj bookmark set $branch --revision $candidate
    print $"($branch): (^jj log --no-graph --revisions $branch --template 'description.first_line()')"
    if $publish {
        ^git push origin $"refs/heads/($branch):refs/heads/($branch)"
        open-pull $branch $"($package): nightly" "Upstream's default branch, built, tested and repaired; it lands with the next release."
    }
}

# Copy into the working copy what `revision` changed since `base`: changed files under pkgs/, and the lock entries and
# manifest blocks of changed inputs, then regenerate the loader. Structural, so neighbouring inputs never conflict.
def apply-changes [revision: string, base: string]: nothing -> nothing {
    let pins = [nix/tamal/manifest.kdl nix/tamal/lock.json nix/tamal/default.nix]
    for path in (^jj diff --from $base --to $revision --name-only | lines | where $it not-in $pins) {
        if (^jj file list --revision $revision $path | str trim) == "" {
            rm --force $path
        } else {
            mkdir ($path | path dirname)
            ^jj file show --revision $revision $path | save --force --raw $path
        }
    }
    let schema = $revision | lock-at | get v
    # When `revision` moved the schema (a nixtamal update), bring the working copy's manifest and lock to it first, and
    # compare against `base` in that schema too, so only the inputs `revision` changed count as changed.
    let before = if ($base | lock-at | get v) == $schema {
        $base | lock-at | get i
    } else {
        let nixtamal = nixtamal-at $revision
        ^$nixtamal upgrade --quiet $"--directory=($root)/nix/tamal"
        let upgraded = mktemp --directory
        ^jj file show --revision $base nix/tamal/lock.json | save --raw $"($upgraded)/lock.json"
        ^jj file show --revision $base nix/tamal/manifest.kdl | save --raw $"($upgraded)/manifest.kdl"
        ^$nixtamal upgrade --quiet $"--directory=($upgraded)"
        let lock = open $"($upgraded)/lock.json" | get i
        rm --recursive $upgraded
        $lock
    }
    let after = $revision | lock-at | get i
    let manifest = ^jj file show --revision $revision nix/tamal/manifest.kdl
    for input in ($after | columns | where {|input| ($before | get --optional $input) != ($after | get $input) }) {
        replace-block $input ($manifest | input-block $input)
        let file = $"($root)/nix/tamal/lock.json"
        open $file | upsert i {|lock| $lock.i | upsert $input ($after | get $input) } | tamal-layout | save --force --raw $file
    }
    load-shell
    ^nixtamal lock --no-tui
}

def lock-at []: string -> record {
    ^jj file show --revision $in nix/tamal/lock.json | from json
}

# The nixtamal binary `revision` pins, built from that revision's tree.
def nixtamal-at [revision: string]: nothing -> string {
    let tree = $"builtins.fetchGit {url = \"($root)\"; rev = \"(commit-of $revision)\";}"
    let bin = ^nix build --no-link --print-out-paths --impure --expr $"\(import \(($tree)\) {}\).nixtamal.bin" | lines | last
    $"($bin)/bin/nixtamal"
}

# Land a verified release or update candidate on the latest `main` as one commit, then tag it.
def land [job: record, candidate: string, publish: bool]: nothing -> nothing {
    let message = ^jj log --no-graph --revisions $candidate --template description | str trim
    mut attempts = 0
    loop {
        let previous = commit-of main
        let base = commit-of $"fork_point\(main | ($candidate)\)"
        ^jj new main
        try {
            apply-changes $candidate $base
            check-candidate $job
            ^jj describe --message $message
        } catch {|err|
            ^jj abandon @
            error make {msg: $"($candidate): landing validation failed: ($err.msg)"}
        }
        ^jj bookmark set main --revision @
        if not $publish { break }
        let pushed = ^git push origin "refs/heads/main:refs/heads/main" | complete
        if $pushed.exit_code == 0 { break }
        # Another candidate landed first: land again on top of it.
        $attempts += 1
        ^jj bookmark set main --revision $previous --allow-backwards
        ^jj abandon @
        if $attempts >= 3 { error make {msg: $"($candidate): main kept moving; ($pushed.stderr | str trim)"} }
        ^git fetch origin main
        if (commit-of "main@origin") == $previous {
            error make {msg: $"($candidate): push failed without main moving; ($pushed.stderr | str trim)"}
        }
        ^jj bookmark set main --revision "main@origin" --allow-backwards
    }
    let tags = match $job.kind {
        release => {
            let commit = commit-of main
            ^git tag --force $"($job.name)/stable" $commit
            let tag = $"($job.name)/releases/((pinned $job.name).fv)"
            if (^git tag --list $tag | str trim) == "" { ^git tag $tag $commit }
            [$"($job.name)/stable" $tag]
        }
        update => {
            affected $job | where $it in (plugin-names) | each {|plugin| tag-plugin $plugin } | flatten
        }
    }
    print $"main: ($message | lines | first)"
    if $publish {
        for tag in $tags { ^git push --force origin $"refs/tags/($tag)" }
        settle-pulls $candidate ...(if $job.kind == release { [$"($job.name)/nightly"] } else { [] })
    }
}

# Tag `main` for a Nushell plugin that builds there: `<plugin>/stable`, and `<plugin>/releases/<version>`, which
# moves with each newer commit that still compiles as that `<crate version>-nu-<nushell version>`.
def tag-plugin [plugin: string]: nothing -> list<string> {
    let commit = commit-of main
    let version = ^nix eval --raw --file . $"($plugin).version" | str trim
    ^git tag --force $"($plugin)/stable" $commit
    ^git tag --force $"($plugin)/releases/($version)" $commit
    print $"($plugin): ($version) stable at ($commit | str substring 0..11)"
    [$"($plugin)/stable" $"($plugin)/releases/($version)"]
}

def pinned [input: string]: nothing -> record {
    open $"($root)/nix/tamal/lock.json" | get i | get $input
}

def lock-packages []: nothing -> list<string> {
    (glob $"($root)/pkgs/*/lock.nix") ++ (glob $"($root)/pkgs/*/lock.nuon")
    | each { path dirname | path basename } | uniq | sort
}

# Nushell plugins: packages whose directory carries the Cargo.lock `toolkit cargo-lock` generates.
def plugin-names []: nothing -> list<string> {
    glob $"($root)/pkgs/*/Cargo.lock" | each { path dirname | path basename } | sort
}

# Packages whose Cargo.lock `toolkit cargo-lock` generates: the Nushell plugins, and packages with a crate of their own
# in `crate/`, over their pin (searchwala-calf).
def locked-crates []: nothing -> list<string> {
    plugin-names | append (glob $"($root)/pkgs/*/crate/Cargo.lock" | each { path dirname | path dirname | path basename }) | sort
}

# Where `package`'s generated lock lives, and where its crate sits in its build tree (`.src`): a plugin's lock beside
# it, its crate at the tree's root; an own crate's lock in `crate/`, the crate at `<package>/` in the tree.
def lock-layout [package: string]: nothing -> record {
    if ($"($root)/pkgs/($package)/crate/Cargo.lock" | path exists) {
        {lock: $"pkgs/($package)/crate/Cargo.lock", crate: $package}
    } else {
        {lock: $"pkgs/($package)/Cargo.lock", crate: "."}
    }
}

# A package's `lock.nix`, or an empty record for a package without derived hashes, such as nixtamal.
def read-lock [file: path]: nothing -> record {
    if ($file | path exists) { ^nix eval --json --file $file | from json } else { {} }
}

const lock_header = "# Derived hashes and the release tag they were computed for. Written by `toolkit check --fix`; never edit by hand."

# One string literal per key, so iets's `fix-hashes` finds each hash in exactly one place and rewrites it there.
def save-lock [file: path]: record -> nothing {
    let lock = $in
    let keys = $lock | columns | sort-by {|key| if $key == tag { "" } else { $key } }
    let body = if ($keys | is-empty) { "{}" } else {
        ["{" ...($keys | each {|key| $"  ($key) = ($lock | get $key | to json);" }) "}"] | str join "\n"
    }
    $"($lock_header)\n($body)\n" | save --force $file
}

# Older nightlies can restore the JSON lock and its consumer when their package directory is transplanted.
def migrate-lock [package: string]: nothing -> nothing {
    let directory = $"($root)/pkgs/($package)"
    let legacy = $directory | path join lock.nuon
    if not ($legacy | path exists) { return }
    let file = $directory | path join lock.nix
    open --raw $legacy | from nuon | merge (read-lock $file) | save-lock $file
    let expression = $directory | path join default.nix
    open --raw $expression
    | str replace --all 'lib.importJSON ./lock.nuon' 'import ./lock.nix'
    | save --force $expression
    rm $legacy
}

const fake_hash = "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="

# Build `attribute` with iets through the host's Nix daemon. With `--fix`, iets rewrites a fixed-output hash that
# mismatches where evaluation read it, such as a `lock.nix`, and builds again. nixpkgs reads `currentSystem`, which
# pure evaluation lacks, so the evaluation is impure, as `nix build --file` is.
def iets-build [attribute: string, --fix]: nothing -> record {
    let mode = if $fix { "always" } else { "never" }
    let result = ^iets --iets-option fix-hashes $mode build --impure --builder daemon --file $root -A $attribute | complete
    if $result.exit_code != 0 { print --stderr $result.stderr }
    $result
}

# Recompute each package's `lock.nix` from scratch: per key, set a fake hash and let iets write the one the build
# reports. A package pinned to a release archive also records the tag.
@example "Recompute engram's vendorHash" { toolkit hashes engram }
export def hashes [
  ...packages: string # Packages under pkgs/ with a lock.nix; all of them when omitted
]: nothing -> nothing {
    cd $root
    load-shell
    let packages = if ($packages | is-empty) { lock-packages } else { $packages }
    for package in $packages {
        migrate-lock $package
        let file = $"pkgs/($package)/lock.nix"
        let input = pinned $package
        if $input.kd.0 == $archive_kind {
            read-lock $file | upsert tag $input.fv | save-lock $file
        }
        for key in (read-lock $file | columns | where $it != tag) {
            let current = read-lock $file
            $current | upsert $key $fake_hash | save-lock $file
            let builds = targets $package | each {|target| iets-build --fix $target }
            let got = read-lock $file | get $key
            if $got == $fake_hash {
                $current | save-lock $file
                let failed = $builds | where exit_code != 0 | get --optional 0.stderr | default ""
                error make {msg: $"($package): iets fixed no hash for ($key)\n($failed | lines | last 20 | str join "\n")"}
            }
            print $"($package).($key) = ($got)"
        }
    }
}

# Build each package with iets, then its `passthru.tests`. A build that fails on a hash recorded in `lock.nix` gets
# a proposed replacement, as does a release tag that no longer matches the pin; with `--fix`, the tag is rewritten
# and iets fixes the hashes in place as it builds. Any other failure is reported, not fixed.
@example "Check engram and propose fixes" { toolkit check engram }
@example "Check and repair every package" { toolkit check --fix }
export def check [
  --fix # Apply the proposed lock.nix changes and rebuild
  ...packages: string # Packages under pkgs/ with a lock.nix; all of them when omitted
]: nothing -> nothing {
    cd $root
    load-shell
    let packages = if ($packages | is-empty) { lock-packages } else { $packages }
    let results = $packages | each {|package| check-package $package $fix }
    print ($results | table --expand)
    let open = $results | where status not-in [ok fixed]
    if ($open | is-not-empty) {
        error make {msg: $"($open | length) packages need attention: ($open | get package | str join ', ')"}
    }
}

def check-package [package: string, fix: bool]: nothing -> record {
    if $fix { migrate-lock $package }
    let file = $"pkgs/($package)/lock.nix"
    let before = read-lock $file
    # An attribute that is not itself an input, such as `default`, has no tag to check.
    let input = open $"($root)/nix/tamal/lock.json" | get i | get --optional $package
    if $input != null and $input.kd.0 == $archive_kind {
        let recorded = $before.tag? | default "none"
        if $recorded != $input.fv {
            if not $fix {
                return {package: $package, status: proposed, changes: [$"tag: ($recorded) -> ($input.fv)"], detail: "run with --fix to apply"}
            }
            $before | upsert tag $input.fv | save-lock $file
        }
    }
    let failed = targets $package | each {|target| iets-build --fix=$fix $target } | where exit_code != 0
    let after = read-lock $file
    let changes = $after | transpose key to | where {|change| ($before | get --optional $change.key) != $change.to } | each {|change|
        $"($change.key): ($before | get --optional $change.key | default none) -> ($change.to)"
    }
    if ($failed | is-not-empty) {
        let stderr = $failed.0.stderr
        if not $fix {
            let proposed = hash-proposals $before $stderr
            if ($proposed | is-not-empty) and ($proposed | all {|change| $change.key != null }) {
                let lines = $proposed | each {|change| $"($change.key): ($change.from) -> ($change.to)" }
                return {package: $package, status: proposed, changes: $lines, detail: "run with --fix to apply"}
            }
        }
        return {package: $package, status: failed, changes: $changes, detail: ($stderr | lines | last 15 | str join "\n")}
    }
    let tests = targets $package | each {|target| test-attributes $target } | flatten
    let broken = $tests | where {|test| (iets-build $test).exit_code != 0 }
    if ($broken | is-not-empty) {
        return {package: $package, status: failed, changes: $changes, detail: $"tests failed: ($broken | str join ', ')"}
    }
    {package: $package, status: (if ($changes | is-empty) { "ok" } else { "fixed" }), changes: $changes, detail: $"($tests | length) tests"}
}

# The `lock.nix` change each hash mismatch in a build's stderr calls for; a null key when the old hash is recorded
# in no key or in several.
def hash-proposals [lock: record, stderr: string]: nothing -> list<record> {
    $stderr | parse --regex '(?s)specified:\s+(?<from>sha256-\S+)\s+got:\s+(?<to>sha256-\S+)' | each {|mismatch|
        let keys = $lock | transpose key value | where value == $mismatch.from | get key
        if ($keys | length) == 1 { {key: $keys.0, from: $mismatch.from, to: $mismatch.to} } else { {key: null} }
    }
}

# What building `attribute` means: the attribute itself for a derivation, or each derivation member of a package
# set such as `snix`.
def targets [attribute: string]: nothing -> list<string> {
    let apply = 'p: if p.type or null == "derivation" then [] else builtins.filter (n: (p.${n}.type or null) == "derivation") (builtins.attrNames p)'
    let members = ^nix eval --json --file . $attribute --apply $apply | from json
    if ($members | is-empty) { [$attribute] } else { $members | each {|member| $"($attribute).($member)" } }
}

# The attribute paths of a package's `passthru.tests`, if it has any.
def test-attributes [attribute: string]: nothing -> list<string> {
    let apply = 'p: let t = p.tests or {}; in builtins.filter (n: (t.${n}.type or null) == "derivation") (builtins.attrNames t)'
    let names = ^nix eval --json --file . $attribute --apply $apply | complete
    if $names.exit_code != 0 {
        error make {msg: $"($attribute): test discovery failed: ($names.stderr | str trim)"}
    }
    $names.stdout | from json | each {|name| $"($attribute).tests.($name)" }
}

# A package's companion inputs, named `<package>-*`, such as celld's rusty_v8 archive. Their fresh-cmds read the
# package's pinned source, so they follow it to whatever release or branch head it holds.
def companions [package: string]: nothing -> list<string> {
    open $"($root)/nix/tamal/lock.json" | get i | columns | where $it starts-with $"($package)-"
}

def refresh-companions [package: string]: nothing -> nothing {
    let inputs = companions $package
    if ($inputs | is-not-empty) {
        load-shell
        ^nixtamal refresh --no-tui ...$inputs
    }
}

# Packages whose input on `main` follows upstream releases.
def release-packages []: nothing -> list<string> {
    lock-packages | where {|package| (pinned $package).kd.0 == $archive_kind }
}

def has-bookmark [name: string]: nothing -> bool {
    (^jj bookmark list $name --template 'name' | str trim) != ""
}

def commit-of [revision: string]: nothing -> string {
    ^jj log --no-graph --revisions $revision --template commit_id | str trim
}

# The working copy must be an empty change on top of `main`.
def assert-on-main []: nothing -> nothing {
    if (^jj diff --summary | str trim) != "" {
        error make {msg: "the working copy has changes; commit or discard them first"}
    }
    if (^jj log --no-graph --revisions "@- & main" --template '"x"' | str trim) != "x" {
        error make {msg: "the working copy is not on top of main"}
    }
}

# nixtamal writes its lock with one input per line; keep that layout so diffs stay one line per input.
def tamal-layout []: record -> string {
    let lock = $in
    let entries = $lock.i | transpose name value | each {|entry| $"($entry.name | to json):($entry.value | to json --raw)" } | str join "\n,"
    $"{\"v\":($lock.v | to json)\n,\"i\":{\n($entries)\n}\n,\"p\":($lock.p | to json --raw)\n}"
}

# Input `name`'s block in a manifest's text.
def input-block [name: string]: string -> list<string> {
    let lines = $in | lines
    let start = $lines | enumerate | where item == $"\t($name) {" | get --optional 0.index
    if $start == null { error make {msg: $"the manifest has no input ($name)"} }
    let end = $lines | enumerate | skip ($start + 1) | where item == "\t}" | get 0.index
    $lines | skip $start | first ($end - $start + 1)
}

# Replace input `name`'s block in the working copy's manifest.
def replace-block [name: string, block: list<string>]: nothing -> nothing {
    let file = $"($root)/nix/tamal/manifest.kdl"
    let lines = open --raw $file | lines
    let start = $lines | enumerate | where item == $"\t($name) {" | get 0.index
    let end = $lines | enumerate | skip ($start + 1) | where item == "\t}" | get 0.index
    ($lines | first $start) ++ $block ++ ($lines | skip ($end + 1)) | str join "\n" | $in + "\n" | save --force $file
}

# Set input `name`'s lock entry in the working copy, then let nixtamal regenerate its loader.
def set-lock-entry [name: string, entry: record]: nothing -> nothing {
    let file = $"($root)/nix/tamal/lock.json"
    open $file | upsert i {|lock| $lock.i | upsert $name $entry } | tamal-layout | save --force --raw $file
    load-shell
    ^nixtamal lock --no-tui
}

# Where a release package's upstream lives, from its archive URL on `main` (or its `upstreamRepository`), and the
# default branch a nightly follows, null when it has none.
def upstream [package: string]: nothing -> record {
    let url = (pinned $package).kd.1.ur
    let archive = $url | parse --regex '^(?<repository>https://github\.com/[^/]+/[^/]+)/archive/' | get --optional 0.repository
    if $archive == null {
        # A release fetched from elsewhere (Waterfox's CDN) names the GitHub repository its tags come from, and has no
        # branch build to follow.
        let repository = ^nix eval --raw --file . $"($package).upstreamRepository" | str trim
        return {repository: $repository, branch: null}
    }
    let branch = ^git ls-remote --symref $"($archive).git" HEAD
    | parse --regex 'ref: refs/heads/(?<branch>\S+)\s+HEAD' | get 0.branch
    {repository: $archive, branch: $branch}
}

# Copy a package's state at `revision` into the working copy: its `pkgs/<package>/`, its manifest block and its
# lock entry. Structural, so neighbouring inputs in the lock or manifest never conflict.
def transplant [package: string, revision: string]: nothing -> nothing {
    let directory = $"pkgs/($package)"
    rm --recursive --force $directory
    for file in (^jj file list --revision $revision $directory | lines) {
        mkdir ($file | path dirname)
        ^jj file show --revision $revision $file | save --force --raw $file
    }
    replace-block $package (^jj file show --revision $revision nix/tamal/manifest.kdl | input-block $package)
    set-lock-entry $package (^jj file show --revision $revision nix/tamal/lock.json | from json | get i | get $package)
}

def nightly-message [package: string, merged: bool]: nothing -> string {
    let git = (pinned $package).kd.1
    let title = $"($package): nightly ($git.lr | str substring 0..11) from ($git.rf.1), ($git.dt | str substring 0..9)"
    if $merged { $"($title)\n\nMerges main at (commit-of main | str substring 0..11)." } else { $title }
}

# The head of `branch` in a Git repository.
def branch-head [repository: string, branch: string]: nothing -> string {
    ^git ls-remote --exit-code $repository $"refs/heads/($branch)" | split row "\t" | first
}

# Advance each nightly branch whose upstream moved: `plan` then `verify` for their nightly jobs, locally.
@example "Advance every nightly" { toolkit nightly }
export def nightly [...packages: string]: nothing -> nothing {
    let candidates = plan ...$packages --kind nightly
    if ($candidates | is-not-empty) { verify ...$candidates }
}

# Land every new upstream release, locally: `plan` then `verify` for their release jobs. A package already at its
# newest release, or a Nushell plugin, is checked and its stable tag moved instead.
@example "Release every package with a new upstream tag" { toolkit release }
export def release [...packages: string]: nothing -> nothing {
    let candidates = plan ...$packages --kind release
    if ($candidates | is-not-empty) { verify ...$candidates }
    let landed = $candidates | each { str replace "ci/release/" "" }
    let requested = if ($packages | is-empty) { release-packages } else { $packages }
    for package in ($requested | where $it not-in $landed) {
        check $package
        if $package in (plugin-names) {
            tag-plugin $package | ignore
        } else {
            let commit = commit-of main
            ^git tag --force $"($package)/stable" $commit
            let tag = $"($package)/releases/((pinned $package).fv)"
            if (^git tag --list $tag | str trim) == "" { ^git tag $tag $commit }
            print $"($package): ((pinned $package).fv) stable at ($commit | str substring 0..11)"
        }
    }
}

# Refresh the inputs `main` owns, locally: `plan` then `verify` for their update jobs. Each lands on its own; one whose
# new pin does not build stays unlanded, so `main` keeps its last good pin.
@example "Refresh every input main owns" { toolkit update }
export def update [...inputs: string]: nothing -> nothing {
    let candidates = plan ...$inputs --kind update
    for candidate in $candidates {
        try { verify $candidate } catch {|err| print $"($candidate): not landed: ($err.msg | lines | first)" }
    }
}

# A release's commit message: title, upstream release URL and notes (capped), and trailers naming the nightly
# it squashes.
def release-message [package: string, repository: string, tag: string, nightly: any]: nothing -> string {
    let path = $repository | url parse | get path | str trim --char '/'
    let notes = try {
        http get --headers [Accept application/vnd.github+json] $"https://api.github.com/repos/($path)/releases/tags/($tag)"
    } catch { null }
    let url = $notes.html_url? | default $"($repository)/releases/tag/($tag)"
    let body = $notes.body? | default "" | str replace --all "\r" "" | str trim | lines
    let shown = if ($body | length) > 40 { ($body | first 40) ++ ["", $"Full notes: ($url)"] } else { $body }
    let trailers = if $nightly == null { [] } else {
        [$"Squashed-From: ($package)/nightly@($nightly)" $"Pull-Request: ($package)/nightly"]
    }
    [$"($package): ($tag | str replace --regex '^v' '')" "" $url]
    | append (if ($shown | is-empty) { [] } else { [""] ++ $shown })
    | append (if ($trailers | is-empty) { [] } else { [""] ++ $trailers })
    | str join "\n"
}

# Regenerate each generated `Cargo.lock` for its package's pinned source: a Nushell plugin's for the Nushell its build
# targets, an own crate's for the release it is assembled over.
@example "Regenerate nu_plugin_ws's lock" { toolkit cargo-lock nu-plugin-ws }
@example "Regenerate searchwala-calf's lock for its SearchWala" { toolkit cargo-lock searchwala-calf }
export def cargo-lock [
  ...packages: string # Packages under pkgs/ with a generated lock; all of them when omitted
]: nothing -> nothing {
    cd $root
    let packages = if ($packages | is-empty) { locked-crates } else { $packages }
    for package in $packages {
        let layout = lock-layout $package
        let source = ^nix build --no-link --print-out-paths --file . $"($package).src" | str trim
        let work = mktemp --directory --tmpdir cargo-lock.XXXXXX
        try {
            ^cp --recursive --no-preserve=mode $"($source)/." $work
            let crate = $work | path join $layout.crate
            ^nix shell --impure --expr "(import (import ./nix/tamal {}).nixpkgs {}).cargo" --command cargo update --workspace --manifest-path ($crate | path join Cargo.toml)
            cp --force ($crate | path join Cargo.lock) $layout.lock
        } catch {|err|
            rm --recursive --force $work
            error make {msg: $"($package): ($err.msg)"}
        }
        rm --recursive --force $work
    }
}
