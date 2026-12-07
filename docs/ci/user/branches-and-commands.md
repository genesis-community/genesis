# Branches and Commands

Once a repository has a pipeline enabled, the branch you are standing on decides what a Genesis command is allowed to do. This page says which branch each command expects, why it refuses where it refuses, and how to ask a command about the version an environment is actually running rather than about the tip of its branch.

Most of this applies only to a repository with a pipeline. With `pipeline.enabled` off, no command is refused for the branch you are standing on and none of them switches branches under you. The one thing you still meet is the pair of deployed-commit flags at the end of this page, which are refused outright off a pipeline, because the branch session that makes them safe opens only under one.

## The branches a pipeline repository carries

A pipeline repository keeps the environment files on one branch and the delivered state on others. The branch you are on falls into one of five kinds, and Genesis works out which by reading the environments the repository declares rather than by matching a naming pattern.

| Kind | What it is | Who writes to it |
|------|------------|------------------|
| Control | The branch the environment files live on, and the source every delivery is read from | You, and the commands that commit on your behalf |
| Deployment | One branch per deployment, named for the deployment slug, holding what was delivered to it | `genesis propagate` |
| Pull request | The branch a propagation run opens a pull request from, for an environment whose `require_pr` asks for one | `genesis propagate`, which rewrites it each run |
| Artifacts | The branch reserved for a deployment's artifacts | Nothing yet. Genesis recognises the name so that it can refuse a command standing there, and no command writes the branch |
| Feature | Any other branch, which is where you do work that is headed for control | You |

The last four are derived, which means Genesis composes their names from the environments it finds rather than reading them from configuration. A branch that matches none of them is a feature branch.

## The two classes of command

Every pipeline-aware command declares one of two classes, and `genesis help` prints the class beside the command so you can see it without running anything.

A **pre-deploy** command changes what will be delivered, so it belongs on control or on a feature branch cut from control. The help listing marks it `[control]`. The commands in this class are `genesis new`, `genesis <env> check-secrets`, `genesis <env> secrets`, `genesis <env> add-secrets`, `genesis <env> rotate-secrets`, `genesis <env> remove-secrets`, `genesis pipeline-apply`, `genesis pipeline-status`, `genesis pipeline-describe`, `genesis pipeline-hold`, and `genesis pipeline-release`.

`genesis propagate` declares the same class and is excused the check, because it goes to control of its own accord inside its own session and leaves you on the branch you started on. It takes no argument and you can run it from anywhere.

A **deployed-state** command reports on or acts on what was deployed, so it runs against a deployment branch and Genesis puts you back where you started when it finishes. The help listing marks it `[env branch]`. The commands in this class are `genesis <env> deploy`, `genesis <env> pending-changes`, `genesis <env> bosh`, `genesis <env> info`, and `genesis <env> do`, which runs a kit's addon.

The class is declared once, at the command's registration, and the same declaration drives both the refusal and the help marker, so the listing and the refusal cannot disagree about what a command expects.

A command given as a subcommand of `genesis pipeline` is the same command, so it has the same class: `genesis pipeline apply` stands where `genesis pipeline-apply` does. `genesis help` lists the `pipeline-*` commands under the one name, and `genesis pipeline -h` prints each with its marker. See [genesis pipeline, and its subcommands](cli-commands.md#genesis-pipeline-and-its-subcommands).

The secrets commands can be given the same way, as subcommands of `genesis <env> secrets`: `list`, `check`, `add`, `rotate` and `remove`, and `provider` for the repository's secrets provider. `genesis <env> secrets check` is `genesis <env> check-secrets`, with the same class, and every name used on this page still works. `genesis <env> secrets` with no subcommand lists the environment's secrets, as it always has.

## What a pre-deploy command refuses

Run a pre-deploy command from a deployment branch, a pull request branch, or an artifacts branch and it refuses at `DATAERR` without switching anything. Running `genesis <env> add-secrets` from a deployment branch is the refusal you are most likely to meet first. Derived branches never carry a commit made by hand, so the way out is to move to control or to a feature branch cut from it, and the refusal prints the checkout that does it.

The refusal switches nothing on purpose. You chose the branch you are on, so putting you somewhere else without asking would be Genesis deciding where your work belongs.

Control itself is permitted, with one exception. Where `pipeline.source_control.control_requires_pr` is set, the branch protection it derives blocks a direct push, so a command that commits on control expects a feature branch instead and says so.

`genesis pipeline-commit` is how a change made on either gets to control. It commits where you stand, pushes that to a pull request branch named `control-pr/<summary>`, and opens the pull request, so nothing is pushed to control directly. See [its entry in the CLI reference](cli-commands.md#genesis-pipeline-commit).

## The three conditions a feature branch has to meet

A feature branch is permitted only where all three of these hold, and the refusal names the one that failed along with the command that fixes it.

1. **Control has been fetched.** Genesis measures your branch against control's tip as it stands on the remote, so a clone that has never fetched control has nothing to measure against. Fetch it, and cut the branch from what arrives.

2. **The branch descends from control's refreshed tip.** A branch cut before the last change landed on control carries an older set of environment files, so a check for an existing environment would be reading a topology that has moved on. Rebase onto the refreshed tip.

3. **The branch is not named for an environment.** A branch called `prod2` occupies the ref that a deployment branch for an environment named `prod2` would need, so the two could never stand side by side. Rename the branch.

Genesis refreshes control before it classifies your branch, whether it ends up permitting the branch or refusing it, so where a command ends tells you nothing about whether it fetched. Two commands are the exception. `genesis pipeline-status` reads the remote itself, once, so the check makes no refresh for it, and under `--no-refresh` neither makes any network call. `genesis pipeline-describe` makes none at all, and answers from what the repository already holds.

A detached HEAD is neither control nor derived, and it is allowed through. A repository with no commits at all is refused earlier, by the pre-flight, which names the commit that fixes it.

## Asking about the deployed commit

A deployment branch's tip is the newest thing delivered to an environment, which is not always the version the environment is running. The commit an environment is actually running is recorded in its last successful deployment, and two flags ask Genesis to target that commit instead of the tip.

`--redeploy` on `genesis <env> deploy` and `--as-deployed` on `genesis <env> bosh`, `genesis <env> info`, `genesis <env> check-secrets`, `genesis <env> add-secrets`, `genesis <env> rotate-secrets`, and `genesis <env> remove-secrets` mean the same thing. Both target the deployed commit, which is checked out detached inside the branch session, and the branch you started on is restored when the command finishes.

`genesis <env> bosh`, `genesis <env> info` and `genesis <env> do` target the deployed commit by default, because a report on an environment means a report on what it is running, and an addon acts on what is running. An environment that has never deployed through the pipeline has no such commit, and these run where you stand. The others target the tip unless you say otherwise.

Naming either flag in a repository whose pipeline is off is refused at `CONFIG`. The deployed commit is recorded in every repository, but the branch session that makes checking it out safe opens only under a pipeline, so outside one there is nothing to assert the tree clean, to hold the switch lock, or to put you back where you started.

Naming either flag for an environment whose file is not in the tree you are standing on is refused at `CONFIG` as well. That file travels on control and on the environment's own deployment branch, so standing on one environment's deployment branch and asking about another is the state that raises it.

## Which Genesis runs a deployed-state command

A deployment branch holds what was delivered to it: the environment's files, the repository's `.genesis/config` as it was then, and the Genesis embedded at `.genesis/bin/genesis` as it was then. The Genesis you call may be newer than all three. So the Genesis you call answers for control's configuration, and a deployment branch's configuration is read and judged by the Genesis embedded on that branch.

For a deployed-state command, the Genesis you call switches to the deployment branch, runs the command with the Genesis embedded there, puts you back where you started, and exits with that command's exit code. It says so in one line:

```
Running this with the Genesis embedded on qa/bosh (3.2.0).
```

This is what the pipeline's own tasks do, so a command run by hand behaves as the pipeline's run of it would for that environment. It also means the command behaves as that embedded version does: an option that version does not have is refused by it, in its own words.

The Genesis you call runs the command itself, and judges the branch's configuration itself, in three cases:

| Case | Why |
|------|-----|
| The embedded Genesis is the one you called | There is nothing to hand over to. |
| The branch carries no embedded Genesis | There is no other Genesis to judge it. |
| The embedded file is not a packed Genesis | A script copied out of a source checkout cannot be run from there. |

Two builds are the same Genesis when their version, commit and build time agree and neither was built from uncommitted changes. Where the version agrees and the rest does not, the two files are compared byte for byte.

Two options change which Genesis and which configuration are used. They go ahead of the command, and apply only to a deployed-state command in a repository with a pipeline.

| Option | Effect |
|--------|--------|
| `--use-embed-branch <branch>` | Run the command with the Genesis embedded on that branch. |
| `--use-embed-branch none` | The Genesis you called runs the command itself. |
| `--use-config-branch <branch>` | Read `.genesis/config` from that branch in place of the deployment branch's. Given by itself, the Genesis you called runs the command with that configuration. |
| both | The Genesis embedded on the first branch runs the command with the second branch's configuration. |

```
genesis qa --use-config-branch control bosh vms
genesis qa --use-embed-branch control --use-config-branch control bosh vms
```

The first is the one to reach for when an environment's deployment branch is older than the Genesis you have and its own embedded Genesis is not the one you want: the Genesis you called does the work with control's configuration, which it is expected to accept.

With both options, the embedded Genesis has to be recent enough to know `--use-config-branch`. One that is not is refused before anything runs, since it would read the deployment branch's own configuration without saying so.

## Which Genesis runs propagate in a pipeline task

A pipeline task runs `genesis propagate` with the Genesis embedded on the control commit the build was given. That commit can be older than control's tip: two pushes close together, or a build started by something other than a control commit, leave Concourse's check behind. The run then delivers the tip, and says so, naming both commits.

Where the tip embeds a newer Genesis than the commit the build was given, the run hands over to it: it moves its clone's control forward to the tip and replaces itself with the Genesis embedded there, with the same arguments. It does this before it reads the tip's configuration, because a commit that brings a newer Genesis may also set a key only that Genesis knows.

```
This build was given control@1fec0517, and origin/control has moved on since.  The tip embeds a newer Genesis (3.2.1, where control@1fec0517 embeds 3.2.0), so handing over to it to propagate control@005f6dd6.
```

"Newer" is told by the version each embedded copy says it is. The run carries on with the Genesis it has, and says why, in these cases:

| Case | Why |
|------|-----|
| The tip embeds the same Genesis | There is nothing to hand over to. |
| The tip embeds the same version, or an older one | A build is never handed back to an older Genesis. |
| Either copy does not say which Genesis it is, or the given commit embeds none | The two cannot be told apart, so the one running reads the tip. |

This applies to a pipeline task alone. Run by hand, `genesis propagate` uses the Genesis you called, and a control that is behind its remote is refused.

**When you bring a newer Genesis into a repository, embed it in a commit of its own and push that first.** Set any configuration key only the new Genesis knows in a later push. A repository whose embedded Genesis predates this hand-over still reads the tip's configuration before it looks at which Genesis the tip embeds, so a single push that does both can fail one propagate build with `unknown configuration key`. The build Concourse makes for the tip itself then succeeds, since it is run by the new Genesis.

## Commands a kit's hook runs

A kit's hook can call back into Genesis. The helper's `bosh` function runs `genesis <env> bosh`, and a hook may run any other command the same way. Such a command runs inside the one that is running the hook, and it stands where that one stands: on the same branch, at the same commit. It opens no session and switches no branch, whichever environment it names and whichever class it declares.

So while a deploy is running an environment's hooks on its deployment branch, a `genesis <env> bosh vms` or `genesis <env> info` from one of them reads that same tree, and does not go looking for the deployed commit as it would from your terminal. That is what a hook expects: it is asking about the deployment it is in the middle of.

This holds under every command that runs on a deployment branch, which are `deploy`, `pending-changes`, `bosh`, `info` and `do`. So an addon you run from control stands on the deployed commit of its environment's branch while it runs, and what it calls back with stands there too.

A hook run by a command outside that class, the `new` hook of `genesis new` for instance, starts its callbacks as you would start them yourself.

## Running one command without the pipeline

`--disable-pipeline` has a single run act as though the repository had no pipeline. It is for the day the pipeline cannot be used, or when its own configuration is what stands in the way.

```
genesis qa --disable-pipeline bosh vms
```

| What changes for that run | |
|------|-----|
| The `pipeline` section of `.genesis/config` | Not read. Nothing in it is checked, so a key your Genesis no longer knows does not refuse the command. The rest of the file is checked as always. |
| Branches | None is switched to. The command runs on the tree you are standing on, with the Genesis you called, and nothing is handed to an embedded Genesis. |
| The pipeline's records | Nothing is recorded. A deploy made this way is not tracked as the environment's deployed commit and is not followed by a propagate, so the pipeline's jobs and `genesis pipeline-status` will not know of it. |
| `genesis pipeline-apply` and `genesis propagate` | Refuse, as in any repository without a pipeline. |
| `--use-embed-branch` and `--use-config-branch` | Refused, since no deployment branch is read. |

Nothing is written. `.genesis/config` keeps its own `pipeline.enabled`, and `genesis config` reads and writes that file as it is, whether or not the option is given.

The run says all of this once, in a yellow box titled `The pipeline is off for this run`, before it does anything. A kit hook that calls Genesis back acts the same way and does not repeat it. With `--quiet` the box is replaced by a one-line warning, so the pipeline is never switched off without a word.

Setting `GENESIS_DISABLE_PIPELINE=1` in the environment asks for the same thing as the option. Prefer the option: a variable left set in a shell switches the pipeline off for every command run from it.
