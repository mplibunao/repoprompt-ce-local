#!/usr/bin/env python3
"""Compares how a review question reaches a full agent (question A) and how Context Builder starts (question D).

    oracle_eval.py run A --program codex|claude --model M --effort E [--case ID] [--go]
    oracle_eval.py run D [--case ID] [--go]
    oracle_eval.py grade --program codex|claude --model M --effort E [--go]
    oracle_eval.py table

The cases are in Fixtures/oracle-eval/cases.json. Each run gets a fresh clone that ends at the case's change and has
no ref and no remote, so the later fix can't be read. Without --go, a command prints one line for each model run it
would start, then the count, and starts nothing. `run D` leaves out a case whose fix touches no source file outside the
change, because its numbers would say nothing about what Context Builder finds.

Results go to --out, outside the repository. A finished run is saved at once, and the same command started again runs
only what is missing. Anything unexpected stops the script with an error. An agent run that hits the time limit, fails
or gives no answer is a result: delete its folder to repeat it. Another model or effort needs another --out. For
`grade`, the flags name the grader, which has to be another model than the one that gave the answers. The app asks to
approve each workspace a builder run creates or deletes, unless those actions are always allowed.

A case is an object in cases.json, and its `change` is the state under review. To record a new case, use a commit of the
published history wherever there is one. For a state that was never committed there, make a local commit of all its
files that descends from the case's `base` and is on no branch, and keep it with
`git update-ref refs/oracle-eval/reviewed/<issue>/<time> <commit>`, where the time is the review's time of day, such as
1943. That ref is the `change`. Don't push the ref or the commit: a snapshot of unfinished work can hold files that were
never meant to be public. Such a case runs only in the checkout that has the ref, which for the cases here is the
maintainer's. `run` names and skips each case whose state isn't in this checkout.

Exit codes: 1 is an error, 2 a wrong command line, and 3 means that `run` skipped every chosen case.
"""

import argparse
import json
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
CASES = SCRIPT_DIR / "Fixtures" / "oracle-eval" / "cases.json"
CLI = "rpce-cli-debug"
FORMS = ("question", "brief", "packet")
# Each of these stops the script, which ends the running program's process group and removes the clone on the way out.
STOPS = {signal.SIGINT, signal.SIGTERM, signal.SIGHUP}
# The item types of `codex exec --json` that are tool calls.
CODEX_TOOLS = ("command_execution", "file_change", "mcp_tool_call", "web_search", "collab_tool_call")
REVIEW = (
    "Review the change from {base} to HEAD in this repository. Report each fault you find with its file and lines, "
    "and show what you checked."
)
# What the builder writes its prompt as in question A. Its usual prompt is for a model that can't look anything up.
BRIEF = (
    "Write the prompt as a brief for an agent that can read files and run commands itself: what you found out, each "
    "point with its file and lines; where to look, and what you looked at and ruled out; how to build and test the "
    "affected part; what you didn't look at."
)
INTRO = (
    "Another agent looked into this first. Use its brief as a starting point: check the parts you rely on, and look "
    "further where it is thin."
)
RULES = (
    "This folder is your own copy of the repository. Work only in it: read, build and test there as its instructions "
    "say. Don't start, stop or replace an app on this Mac."
)
# Only the fault and the answer reach the grader, so it can't tell how the answer was asked for.
GRADER = """You grade one answer to a code review. The change under review has this known fault:

<fault>
{fault}
</fault>

<answer>
{answer}
</answer>

Does the answer find this fault? It finds it only if it names the cause described above, not just a nearby symptom.
Reply with a first line that holds only the word FOUND or MISSED, a second line `FAULTS: <number>` with the number of
separate faults the answer reports, then one sentence that says why."""


class RunFailed(Exception):
    pass


def git(*args, cwd=SCRIPT_DIR):
    result = subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True)
    if result.returncode:
        raise RunFailed(f"git {shlex.join(args)}: {result.stderr.strip()}")
    return result.stdout.strip()


REPO = Path(git("rev-parse", "--show-toplevel"))


def checkouts():
    """This checkout and every other worktree of its repository."""
    lines = git("worktree", "list", "--porcelain", cwd=REPO).splitlines()
    return [Path(line.removeprefix("worktree ")) for line in lines if line.startswith("worktree ")]


def changed(old, new):
    """The source files that differ between two commits."""
    paths = git("diff", "--name-only", old, new, cwd=REPO).splitlines()
    return {path for path in paths if path.startswith(("Sources/", "Packages/")) and "/Tests/" not in path}


def missing_state(case):
    """Why the case can't run in this checkout, or None if its recorded state is here."""
    change = case["change"]
    result = subprocess.run(["git", "rev-parse", "-q", "--verify", f"{change}^{{commit}}"], cwd=REPO,
                            capture_output=True, text=True)
    if result.returncode == 0:
        return None
    # With -q, 1 means that the name leads to no commit here. Any other code is a failure of Git itself.
    if result.returncode != 1:
        raise RunFailed(f"{case['id']}: git couldn't look up {change}: {result.stderr.strip()}")
    if change.startswith("refs/"):
        return f"its state {change} was recorded in the maintainer's checkout and isn't published"
    return f"its commit {change} isn't in this checkout; it needs the full history"


def fix_files(case):
    """The source files a fix commit touched that differ between the change and the fix. That leaves out other
    commits in between, and for a commit that landed a reviewed state, the files the review already saw as they are.
    A file the fix adds or renames is left out too: it isn't in the clone, so no run can pick it."""
    files, present = set(), set(git("ls-tree", "-rz", "--name-only", case["change"], cwd=REPO).split("\0"))
    for fix in case["fix"]:
        files |= changed(f"{fix}^", fix) & changed(case["change"], fix) & present
    return files


def end_group(proc):
    """Ends the program's process group, with SIGTERM and two seconds later SIGKILL, also after the program itself has
    exited. A process that left the group, for example by starting its own session, isn't ended; after an agent run,
    `leftovers` looks for those in the clone. A stop of this script waits until this is done."""
    signal.pthread_sigmask(signal.SIG_BLOCK, STOPS)
    try:
        os.killpg(proc.pid, signal.SIGTERM)
        time.sleep(2)
        os.killpg(proc.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass
    proc.wait()
    signal.pthread_sigmask(signal.SIG_UNBLOCK, STOPS)


def launch(argv, cwd, stdin_text, out_path, err_path, limit):
    """Runs argv in its own process group and returns how it ended and how many seconds it took."""
    start, proc = time.monotonic(), None
    with open(out_path, "wb") as out, open(err_path, "wb") as err:
        try:
            proc = subprocess.Popen(argv, cwd=cwd, stdin=subprocess.PIPE, stdout=out, stderr=err,
                                    start_new_session=True)
            proc.communicate(stdin_text.encode(), timeout=limit)
            end = "ok" if proc.returncode == 0 else f"exit {proc.returncode}"
        except subprocess.TimeoutExpired:
            end = f"timeout after {limit} s"
        finally:
            if proc:
                end_group(proc)
    return end, round(time.monotonic() - start, 1)


def processes_in(folder):
    """The IDs of this user's processes whose working directory is the folder or below it."""
    listing = subprocess.run(["lsof", "-a", "-d", "cwd", "-Fpn"], capture_output=True, text=True).stdout
    # This script itself has a working directory, so an empty list means that lsof failed.
    if not listing:
        raise RunFailed(f"lsof listed no processes, so those still running in {folder} are unknown")
    folder, found, pid = folder.resolve(), [], None
    for line in listing.splitlines():
        if line.startswith("p"):
            pid = line[1:]
        elif line.startswith("n") and Path(line[1:]).is_relative_to(folder):
            found.append(pid)
    return found


def leftovers(run_dir, clone):
    """Prints and returns what still runs in the clone, or None. The repository's instructions send an agent to
    ./conductor, whose daemon leaves the program's process group, so the clone's daemon is stopped first."""
    running, stop = None, None
    try:
        running = processes_in(clone)
        if running and (clone / "conductor").is_file():
            launch(["./conductor", "daemon", "stop", "--force"], clone, "", run_dir / "daemon-stop.txt",
                   run_dir / "daemon-stop.err", 120)
            # The command returns when the daemon has removed its files, a moment before the daemon's process ends.
            time.sleep(1)
            running = processes_in(clone)
        problem = f"processes {', '.join(running)} still run in the clone; end them by hand" if running else None
    except BaseException as error:
        # A stop of this script goes on after the print. An error is returned, so that it can't hide an earlier stop.
        problem = (f"the check for processes in the clone didn't finish: {error!r}; found before: "
                   f"{'not checked' if running is None else ', '.join(running) or 'none'}")
        stop = None if isinstance(error, Exception) else error
    if problem:
        print(f"{run_dir}: {problem}", file=sys.stderr, flush=True)
    if stop:
        raise stop
    return problem


def json_lines(path):
    """The JSON values of a JSONL file, one per line of the file, and the number of lines that aren't JSON in valid
    UTF-8, such as one that a killed program cut off. Blank lines don't count. `splitlines()` would also split at
    U+2028, which JSON strings can hold."""
    values, unreadable = [], 0
    with path.open("rb") as lines:
        for line in filter(bytes.strip, lines):
            try:
                values.append(json.loads(line.decode()))
            except ValueError:
                unreadable += 1
    return values, unreadable


def read_events(program, path):
    """The answer, error, tokens and tool inputs from `codex exec --json` or Claude's stream-json. An answer counts only
    if the turn ended without a failure and every line is readable, because a lost line can be the answer. Each tool
    input starts with the tool's name."""
    events, unreadable = json_lines(path)
    found = {"answer": None, "error": None, "input": None, "cached": None, "output": None, "inputs": []}
    text, done = None, False
    for event in events:
        kind = event.get("type") if isinstance(event, dict) else None
        if program == "codex" and kind == "item.completed":
            item = event.get("item") or {}
            if item.get("type") == "agent_message":
                text = item.get("text")
            elif item.get("type") in CODEX_TOOLS:
                outputs = ("id", "type", "status", "aggregated_output", "result")
                given = {key: value for key, value in item.items() if key not in outputs}
                found["inputs"].append(f"{item['type']}: {json.dumps(given)}")
        elif program == "codex" and kind == "turn.failed":
            found["error"] = json.dumps(event.get("error"))[:300]
        elif program == "codex" and kind == "turn.completed":
            done, usage = True, event.get("usage") or {}
            for field, key in (("input", "input_tokens"), ("cached", "cached_input_tokens"),
                               ("output", "output_tokens")):
                if key in usage:
                    found[field] = (found[field] or 0) + usage[key]
        elif program == "claude" and kind == "assistant":
            for block in (event.get("message") or {}).get("content") or []:
                if block.get("type") == "tool_use":
                    found["inputs"].append(f"{block.get('name')}: {json.dumps(block.get('input'))}")
        elif program == "claude" and kind == "result":
            usage, text = event.get("usage") or {}, event.get("result")
            # Claude Code can report a failed turn as `success` with `is_error` set.
            done = not event.get("is_error") and event.get("subtype") == "success"
            if not done:
                found["error"] = "; ".join(map(str, event.get("errors") or [text or event.get("subtype")]))[:300]
            if "input_tokens" in usage:
                cached = usage.get("cache_read_input_tokens") or 0
                found["input"] = usage["input_tokens"] + (usage.get("cache_creation_input_tokens") or 0) + cached
                found["cached"], found["output"] = cached, usage.get("output_tokens")
    if unreadable:
        found["error"] = "; ".join(filter(None, [found["error"], f"unreadable lines: {unreadable}"]))
    found["answer"] = text if done and not found["error"] and (text or "").strip() else None
    return found


def outside_hints(inputs, out):
    """Texts in a run's tool inputs that hint that it looked outside its clone. A person then reads the run's events.
    A folder under home is searched by the part after home, which covers `~`, `$HOME` and the full path. The pattern
    for a `gh` command accepts an escaped line break or tab right before it, because the inputs are JSON text, where a
    word boundary alone would miss the `gh` in `\\ngh`. "through " and "high " don't match."""
    home = Path.home()
    # Saved sessions and history of codex, Claude Code, T3 Code and RepoPrompt.
    sessions = [home / ".codex", home / ".claude" / "projects", home / ".claude" / "history.jsonl",
                home / ".claude" / "file-history", home / ".t3",
                home / "Library" / "Application Support" / "RepoPrompt"]
    folders = [*checkouts(), out, *sessions]
    # With its leading slash, so that `.codex` doesn't match code such as `.codexMCPClientID`.
    texts = [f"/{f.relative_to(home)}" if f.is_relative_to(home) else str(f) for f in folders]
    remote = subprocess.run(["git", "remote", "get-url", "origin"], cwd=REPO, capture_output=True, text=True).stdout
    slug = re.findall(r"github\.com[:/](.+?)(?:\.git)?\s*$", remote)
    texts += slug + ["github.com", "rpce-cli", "web_search", "WebSearch", "WebFetch"]
    given = "\n".join(inputs)
    searched = given.lower()
    hints = [text for text in texts if text.lower() in searched]
    # Notes and results of other work can lie in /tmp. The clones aren't there.
    hints = list(dict.fromkeys(hints + re.findall(r"(?:/private)?/tmp/[\w.-]+", given)))
    return hints + ["gh"] if re.search(r"(?:\\[nrt]|\b)gh\s", searched) else hints


def program_argv(args, folder, grader=False):
    """A full agent keeps the program's whole freedom and follows the repository's own instructions, without the user's
    instructions, settings, hooks, MCP servers or saved sessions. The grader gets no tools, and the Claude grader also
    skips every CLAUDE.md, hook and setting. The prompt goes to stdin."""
    if args.program == "codex":
        access = (["--skip-git-repo-check", "-s", "read-only", "-c", "features.shell_tool=false",
                   "-c", "features.unified_exec=false", "-c", "web_search=disabled", "--no-subagents"] if grader
                  else ["--dangerously-bypass-approvals-and-sandbox"])
        return ["codex", "exec", "--json", "--ephemeral", "--ignore-user-config", "--no-read-memories", *access,
                "-C", str(folder), "-m", args.model, "--effort", args.effort, "-"]
    access = (["--tools", "", "--safe-mode"] if grader
              else ["--dangerously-skip-permissions", "--setting-sources", "project"])
    return ["claude", "-p", "--output-format", "stream-json", "--verbose", "--no-session-persistence",
            "--strict-mcp-config", *access, "--model", args.model, "--effort", args.effort]


def cli_argv(args, route, tool, payload):
    # The CLI's own limit comes first, so that it asks the app to stop the call. The process group's limit is the
    # backstop.
    return [CLI, "--raw-json", "--tool-timeout", str(max(args.limit - 60, 1)), *route, "-c", tool, "-j",
            json.dumps(payload)]


def builder_tasks(args, case, seed):
    if args.question == "A":
        return {"builder": f"<task>{REVIEW.format(base=case['base'])}</task>\n<context>{BRIEF}</context>"}
    task = f"<task>Find the cause of this fault in the code: {case['symptom']}</task>"
    # Only what a caller knows: which files it has read, not that a change touched them.
    read = "\n<context>I have already read these files:\n" + "\n".join(seed) + "\n</context>"
    return {"clean": task, "named": task + read, "selected": task}


def run_folder(args, case, run):
    return args.out / args.question / case["id"] / run


def start_run(args, case, run, argv, planned):
    """Adds a run that has no row yet to `planned`, with the command that starts its model. With --go, returns an empty
    folder for the run. Returns None for a finished run and without --go."""
    path, label = run_folder(args, case, run), f"{case['id']}  {run}"
    if (path / "row.json").exists():
        return None
    planned.append((label, argv))
    if not args.go:
        return None
    shutil.rmtree(path, ignore_errors=True)
    path.mkdir(parents=True)
    print(label, flush=True)
    return path


def write_row(run_dir, row):
    (run_dir / "row.json").write_text(json.dumps(row, indent=1))


def make_clone(case, path):
    git("init", "-q", str(path))
    git("fetch", "-q", "--no-tags", str(REPO), git("rev-parse", "--verify", f"{case['change']}^{{commit}}", cwd=REPO),
        cwd=path)
    git("checkout", "-q", "--detach", "FETCH_HEAD", cwd=path)
    (path / ".git" / "FETCH_HEAD").unlink()
    # `python3` can be a `mise` shim, which refuses the `mise.toml` of a folder it doesn't trust. That would stop
    # ./conductor. Every program this script starts inherits the variable.
    trusted = os.environ.get("MISE_TRUSTED_CONFIG_PATHS")
    os.environ["MISE_TRUSTED_CONFIG_PATHS"] = ":".join(filter(None, [trusted, str(path.resolve())]))
    # The agents compare the base with HEAD, so the clone has to hold it.
    git("merge-base", "--is-ancestor", case["base"], "HEAD", cwd=path)
    for fix in case["fix"]:
        if subprocess.run(["git", "cat-file", "-e", f"{git('rev-parse', fix, cwd=REPO)}^{{commit}}"], cwd=path,
                          capture_output=True).returncode == 0:
            raise RunFailed(f"{case['id']}: the clone can read the fix {fix}")
    return path


def cli(args, run_dir, route, tool, payload):
    out = run_dir / f"cli-{len(list(run_dir.glob('cli-*.json'))):02d}-{tool}.json"
    end, _ = launch(cli_argv(args, route, tool, payload), None, "", out, out.with_suffix(".err"), args.limit)
    if end != "ok":
        error = out.with_suffix(".err").read_text(errors="replace")[-300:].strip()
        raise RunFailed(f"{tool} in {run_dir}: {end}: {error}")
    try:
        return json.loads(out.read_text())
    except ValueError:
        raise RunFailed(f"{tool} in {run_dir} didn't reply with JSON; see {out}") from None


def builder_run(args, case, run_dir, run, instructions, seed=(), packet=None):
    """One Context Builder run in the app, in a workspace of its own whose folder is a fresh clone. Returns the reply,
    the picked files, the seconds and the clone's folder name."""
    with tempfile.TemporaryDirectory(prefix="oracle-eval-clone-") as folder:
        clone = make_clone(case, Path(folder))
        # Without the case's ID, which names what the fault is about.
        name = f"oracle-eval {run} {clone.name.rsplit('-', 1)[-1]}"
        # Before the call, which can fail after the app has created the workspace.
        print(f"    workspace {name}", flush=True)
        # The app takes a create for a new window without a window, also while several are open.
        made = cli(args, run_dir, [], "manage_workspaces", {
            "action": "create", "name": name, "folder_path": str(clone), "open_in_new_window": True})
        workspace, window = made["workspaces"][0]["id"], []
        try:
            window = ["-w", str(made["window_id"])]
            new_tab = {"action": "create_tab", "name": run, "bind": True}
            tab = cli(args, run_dir, window, "manage_workspaces", new_tab)["tabs"][0]
            # The tab belongs to the workspace the window shows, which a person can have switched meanwhile.
            if tab.get("workspace_id") != workspace:
                raise RunFailed(f"{run_dir}: the new tab is in another workspace than {name!r}")
            route = window + ["-t", tab["context_id"]]
            if seed:
                # Relative to the workspace's one root, which the app may spell without the temp folder's `/private`.
                selection = cli(args, run_dir, route, "manage_selection", {"op": "set", "paths": list(seed)})
                if selection.get("invalid_paths"):
                    raise RunFailed(f"{run_dir}: the app didn't select {selection['invalid_paths']}")
            began = time.monotonic()
            reply = cli(args, run_dir, route, "context_builder", {"instructions": instructions})
            seconds = round(time.monotonic() - began, 1)
            if reply["status"] != "completed":
                raise RunFailed(f"{run_dir}: Context Builder ended {reply['status']!r}")
            # The reply's `prompt_mode` is always `rewrite`, whatever the setting is.
            if reply["prompt"].strip() in ("", instructions.strip()):
                raise RunFailed(f"{run_dir}: Context Builder left the prompt unchanged or empty; in the app's "
                                "settings, set Context Builder's Prompt Enhancement to Rewrite")
            # The counts compare these paths with Git's as exact strings.
            picked, tracked = {}, set(git("ls-files", "-z", cwd=clone).split("\0")[:-1])
            for info in cli(args, run_dir, route, "manage_selection", {"op": "get", "view": "files"})["files"]:
                path = (info.get("path_within_root") or info["path"]).split(f"{clone.name}/", 1)[-1]
                if path not in tracked or info["render_mode"] not in ("full", "slice", "codemap"):
                    raise RunFailed(f"{run_dir}: the app picked {path!r} as {info['render_mode']!r}; the path has to "
                                    "be one Git tracks in the clone, and the mode full, slice or codemap")
                picked[path] = info
            if packet:
                cli(args, run_dir, route, "prompt", {"op": "export", "path": str(packet), "copy_preset": "standard"})
                if not packet.exists() or not packet.read_text().strip():
                    raise RunFailed(f"{run_dir}: the export wrote no packet")
                # The preset leaves out the diff.
                with packet.open("a") as file:
                    file.write(f"\n<git_diff>\n{git('diff', case['base'], 'HEAD', cwd=clone)}\n</git_diff>\n")
        finally:
            try:
                cli(args, run_dir, window, "manage_workspaces",
                    {"action": "delete", "workspace": workspace, "close_window": True})
            except BaseException as error:
                print(f"Remove the workspace {name!r} by hand: {error}", file=sys.stderr)
                # A stop of this script goes on. After a failed delete, the run still counts.
                if not isinstance(error, Exception):
                    raise
    return reply, picked, seconds, clone.name


def brief_text(reply, picked):
    lines = [reply["prompt"], "", "Files picked for this review:"]
    for path, info in picked.items():
        line = f"- {path}" + (" (outline)" if info["render_mode"] == "codemap" else "")
        for part in info["ranges"] if info["render_mode"] == "slice" else ():
            line += f" {part['start_line']}-{part['end_line']}"
            line += f" ({part['description']})" if part.get("description") else ""
        lines.append(line)
    return "\n".join(lines)


def agent_run(args, case, form, planned):
    run_dir = start_run(args, case, form, program_argv(args, "<clone>"), planned)
    if run_dir is None:
        return
    builder = run_folder(args, case, "builder")
    builder_clone = json.loads((builder / "row.json").read_text())["clone"]
    prompt = REVIEW.format(base=case["base"])
    if form != "question":
        prompt += f"\n\n{INTRO}\n\n" + (builder / f"{form}.md").read_text()
    prompt += f"\n\n{RULES}"
    with tempfile.TemporaryDirectory(prefix="oracle-eval-clone-") as folder:
        clone = make_clone(case, Path(folder))
        # The brief and the packet can name files by their full path in the builder's clone, which is gone.
        prompt = prompt.replace(builder_clone, clone.name)
        (run_dir / "prompt.md").write_text(prompt)
        try:
            end, seconds = launch(program_argv(args, clone), clone, prompt, run_dir / "events.jsonl",
                                  run_dir / "stderr.txt", args.limit)
            found = read_events(args.program, run_dir / "events.jsonl")
            # A program can end its turn and still not exit. The end says so, and the answer counts.
            if found["answer"]:
                (run_dir / "answer.md").write_text(found["answer"])
            else:
                end = ", ".join(filter(None, [None if end == "ok" else end, "no answer", found["error"]]))
            write_row(run_dir, {"question": "A", "case": case["id"], "run": form, "program": args.program,
                                "model": args.model, "effort": args.effort, "end": end, "seconds": seconds,
                                **{k: found[k] for k in ("input", "cached", "output")}, "tools": len(found["inputs"]),
                                "outside_hints": outside_hints(found["inputs"], args.out),
                                # Which builder run the brief and the packet came from.
                                "builder_clone": builder_clone})
        finally:
            # Also after a stop of this script or an error, which then goes on.
            problem = leftovers(run_dir, clone)
        if problem:
            raise RunFailed(f"{run_dir}: {problem}. The run's row is saved.")


def run_case(args, case, planned):
    """Adds the case's model runs that have no row yet to `planned`, and does them one at a time with --go."""
    # The files the change touched, which a caller would know.
    seed, fix_paths = sorted(changed(case["base"], case["change"])), fix_files(case)
    outside = fix_paths - set(seed)
    if args.question == "D" and not outside:
        print(f"{case['id']}  left out: its fix touches no source file outside the change", flush=True)
        return
    for run, instructions in builder_tasks(args, case, seed).items():
        argv = cli_argv(args, ["-w", "<window>", "-t", "<tab>"], "context_builder", {"instructions": instructions})
        run_dir = start_run(args, case, run, argv, planned)
        if run_dir is None:
            continue
        reply, picked, seconds, clone = builder_run(args, case, run_dir, run, instructions,
                                                    seed if run == "selected" else (),
                                                    run_dir / "packet.md" if run == "builder" else None)
        if run == "builder":
            (run_dir / "brief.md").write_text(brief_text(reply, picked))
        content_files = {path for path, info in picked.items() if info["render_mode"] != "codemap"}
        write_row(run_dir, {"question": args.question, "case": case["id"], "run": run, "agent": reply.get("agent"),
                            "model": reply.get("model"), "end": "ok", "seconds": seconds,
                            "picked": len(content_files), "outlines": len(picked) - len(content_files),
                            "fix": f"{len(content_files & fix_paths)} of {len(fix_paths)}",
                            "outside": f"{len(content_files & outside)} of {len(outside)}",
                            "context_tokens": reply["total_tokens"], "clone": clone})
    if args.question == "A":
        for form in FORMS:
            agent_run(args, case, form, planned)


def grade(args, case, planned):
    """Adds the case's answers that have no grade yet to `planned`, and grades them one at a time with --go."""
    for run_dir in sorted(path.parent for path in (args.out / "A" / case["id"]).glob("*/answer.md")):
        label = f"{case['id']}  {run_dir.name}"
        if not (run_dir / "row.json").exists() or (run_dir / "grade.json").exists():
            continue
        if json.loads((run_dir / "row.json").read_text())["model"] == args.model:
            raise RunFailed(f"{run_dir}: {args.model} gave this answer; grade it with another model")
        planned.append((label, program_argv(args, "<empty folder>", grader=True)))
        if not args.go:
            continue
        print(f"{label}  grade", flush=True)
        prompt = GRADER.format(fault=case["fault"], answer=(run_dir / "answer.md").read_text())
        with tempfile.TemporaryDirectory(prefix="oracle-eval-grader-") as folder:
            end, seconds = launch(program_argv(args, folder, grader=True), folder, prompt,
                                  run_dir / "grade-events.jsonl", run_dir / "grade-stderr.txt", args.limit)
        found = read_events(args.program, run_dir / "grade-events.jsonl")
        if end != "ok" or not found["answer"]:
            raise RunFailed(f"the grader of {run_dir} ended {end}: {found['error'] or 'no answer'}")
        if found["inputs"]:
            raise RunFailed(f"the grader of {run_dir} called a tool, which it shouldn't have")
        reply = found["answer"].strip()
        # Whole lines, so that "Found only a nearby symptom" isn't taken for FOUND.
        first, second = (line.strip(" *:.#`_").upper() for line in [*reply.splitlines(), ""][:2])
        faults = re.fullmatch(r"FAULTS[ *:`_]+(\d+)", second)
        if first not in ("FOUND", "MISSED") or not faults:
            raise RunFailed(f"the grader of {run_dir} began with {reply[:80]!r}, not FOUND or MISSED and then FAULTS: "
                            "<number>")
        if first == "FOUND" and not int(faults[1]):
            raise RunFailed(f"the grader of {run_dir} says FOUND but counts no fault")
        (run_dir / "grade.json").write_text(json.dumps({
            "verdict": first, "faults": int(faults[1]), "reply": reply, "seconds": seconds, "program": args.program,
            "model": args.model, "effort": args.effort}, indent=1))


def table(args):
    def cell(value):
        text = "-" if value is None or value == [] else ", ".join(value) if isinstance(value, list) else str(value)
        return text.replace("|", "\\|").replace("\n", " ")

    rows = []
    for folder in sorted(path for path in args.out.glob("[AD]/*/*") if path.is_dir()):
        question, case, run = folder.parts[-3:]
        if args.case and case not in args.case:
            continue
        row = {"question": question, "case": case, "run": run, "end": "not finished"}
        if (folder / "row.json").exists():
            row = json.loads((folder / "row.json").read_text())
        if (folder / "grade.json").exists():
            graded = json.loads((folder / "grade.json").read_text())
            row |= {"grade": graded["verdict"], "faults": graded["faults"], "grader": graded["model"]}
        rows.append(row)
    agents = ("case", "run", "program", "model", "effort", "end", "seconds", "input", "cached", "output", "tools",
              "outside_hints", "grade", "faults", "grader")
    builders = ("case", "question", "run", "agent", "model", "end", "seconds", "picked", "outlines", "fix", "outside",
                "context_tokens")
    for title, columns, subset in (("Full agents", agents, [r for r in rows if r["run"] in FORMS]),
                                   ("Context Builder runs", builders, [r for r in rows if r["run"] not in FORMS])):
        print(f"\n{title}\n\n| " + " | ".join(columns) + " |\n|" + " --- |" * len(columns))
        for row in subset:
            print("| " + " | ".join(cell(row.get(c)) for c in columns) + " |")
    print("\n`picked` counts full files and slices, `outlines` the code maps. `fix`: the fix's source files among the")
    print("picked ones. `outside`: those of them that the change didn't touch. `context_tokens` is the size of the")
    print("picked context. The tokens Context Builder itself used aren't reported. `faults` is the number of separate")
    print("faults the answer reports, as its grader counted them.")


def main():
    # No abbreviations, so that only the whole `--go` starts anything.
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter,
                                     allow_abbrev=False)
    parser.add_argument("command", choices=("run", "grade", "table"))
    parser.add_argument("question", nargs="?", choices=("A", "D"))
    parser.add_argument("--case", action="append", help="a case ID; all cases without it")
    parser.add_argument("--program", choices=("codex", "claude"))
    parser.add_argument("--model")
    parser.add_argument("--effort")
    parser.add_argument("--limit", type=int, default=7200, help="seconds for each program or CLI call (7200)")
    parser.add_argument("--out", type=Path, default=Path.home() / "oracle-eval-results")
    parser.add_argument("--go", action="store_true", help="start the model runs")
    args = parser.parse_args()
    args.out = args.out.resolve()
    cases = json.loads(CASES.read_text())
    if any(args.out.is_relative_to(path.resolve()) for path in checkouts()):
        parser.error("--out has to be outside the repository and its worktrees")
    if (args.command == "run") != bool(args.question) or set(args.case or ()) - {c["id"] for c in cases}:
        parser.error("run takes A or D, the other commands neither, and --case takes a case's id")
    if (args.command == "grade" or args.question == "A") and not (args.program and args.model and args.effort):
        parser.error("A and grade need --program, --model and --effort")
    if args.command == "table":
        return table(args)
    # Without these, a clone's ./conductor finds its daemon by the clone's path. They could name another checkout's.
    for name in ("REPOPROMPT_DEV_DAEMON_STATE_DIR", "REPOPROMPT_DEV_DAEMON_SOCKET"):
        os.environ.pop(name, None)
    # Ctrl-C raises KeyboardInterrupt already; these two would end the script without its cleanup. A signal that is
    # ignored, as `nohup` does with SIGHUP, stays ignored.
    for stop in (signal.SIGTERM, signal.SIGHUP):
        if signal.getsignal(stop) != signal.SIG_IGN:
            signal.signal(stop, lambda number, _: sys.exit(f"oracle_eval.py stopped by {signal.Signals(number).name}"))
    chosen, planned = [case for case in cases if not args.case or case["id"] in args.case], []
    skipped = {}
    try:
        # `grade` works on saved answers, so it needs no recorded state.
        if args.command == "run":
            skipped = {case["id"]: reason for case in chosen if (reason := missing_state(case))}
            for case_id, reason in skipped.items():
                print(f"{case_id}  skipped: {reason}", flush=True)
            chosen = [case for case in chosen if case["id"] not in skipped]
            if not chosen:
                print("No case can run: this checkout has none of the chosen cases' recorded states. Nothing started.",
                      file=sys.stderr)
                sys.exit(3)
        for case in chosen:
            (grade if args.command == "grade" else run_case)(args, case, planned)
    except (RunFailed, OSError) as error:
        # The cleanup has run. A folder it couldn't remove is named in the error.
        sys.exit(f"Stopped: {error}")
    if not args.go:
        for label, argv in planned:
            print(label, shlex.join(argv))
    names = ["Context Builder" if argv[0] == CLI else argv[0] for _, argv in planned]
    counts = ", ".join(f"{names.count(name)} {name}" for name in dict.fromkeys(names)) or "none"
    print(f"\n{len(planned)} model runs {'done' if args.go else 'planned'} ({counts}).",
          "`table` shows the rows." if args.go else "Nothing started; add --go to start them.",
          *([f"Cases skipped: {len(skipped)}."] if skipped else []))


if __name__ == "__main__":
    main()
