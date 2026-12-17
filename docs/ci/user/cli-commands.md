# CLI Commands

Genesis provides `genesis propagate` and a family of `pipeline-*` commands for working with CI pipelines, along with seven retired ones: three v2 commands that predate them, and four that ran inside a legacy Concourse task. This document covers all of them.

Where a command refuses, it exits with a code from `Genesis::Exit` rather than with a bare number, so a pipeline job can tell a refusal from a partial result from a crash. The refusals on this page exit `CONFIG`. A fatal system error exits a bare 1, a usage or option error exits 2, and the prerequisites check exits 86, all three being Genesis precedent that predates the table.

## genesis pipeline, and its subcommands

Every command on this page that is still current can also be given as a subcommand of `genesis pipeline`:

```
genesis pipeline <subcommand> [options and arguments]
genesis <env> pipeline <subcommand> [options and arguments]
```

`genesis pipeline apply --dry-run` is `genesis pipeline-apply --dry-run`: one command under two names, with the same options, the same checks and the same exit codes. The rest of this page uses the hyphenated names, and both forms work wherever one is shown.

| Under | Subcommand | Runs |
| --- | --- | --- |
| Setup | `embed` | `genesis embed` |
| | `apply` (also `push`) | `genesis pipeline-apply` |
| | `diff` | `genesis pipeline-diff` |
| | `describe` | `genesis pipeline-describe` |
| | `graph` | `genesis pipeline-graph` |
| Job control | `jobs` | `genesis pipeline-jobs` |
| | `pause` | `genesis pipeline-pause` |
| | `resume` | `genesis pipeline-resume` |
| Workflow | `commit` | `genesis pipeline-commit` |
| | `propagate` | `genesis propagate` |
| | `status` | `genesis pipeline-status` |
| | `pending-changes` | `genesis <env> pending-changes` |
| | `hold` | `genesis pipeline-hold` |
| | `release` | `genesis pipeline-release` |

`genesis pipeline -h` lists them with a line on each, and `genesis pipeline <subcommand> -h`, or `genesis help pipeline <subcommand>`, shows a subcommand's own help. `genesis help` has one line for `pipeline` and none for the hyphenated `pipeline-*` names, which `genesis help --all` still lists; `embed`, `propagate` and `pending-changes` keep their own lines there as well, beside `pipeline` under Pipeline Management. Like the other pipeline commands, `pending-changes` is refused in a repository that still carries a legacy `ci.yml`, since it reads the deployment branches only a v3 pipeline makes.

`p` is short for `pipeline`: `genesis p apply --dry-run`, `genesis prod p hold "reason"`, and `genesis p` alone for the status.

Four things to know about the form:

- **With no subcommand, `genesis pipeline` is `genesis pipeline status`.** It reports where every environment stands, and takes status's own options, so `genesis pipeline --json` is `genesis pipeline-status --json`. `genesis pipeline -h` is still the help for `pipeline` itself, with the list of subcommands.
- **The subcommand comes directly after `pipeline`,** and its options after the subcommand. `genesis pipeline -n apply` is refused, with the line it should have been, and a word that is no subcommand, such as a misspelt one, is refused with the list of those there are.
- **An environment, where a command takes one, goes before `pipeline`,** as it does before any command: `genesis prod pipeline hold "waiting on the capacity report"`.
- **An environment whose file is `pipeline.yml`, or `p.yml`,** has to be given with its extension, as `genesis pipeline.yml deploy`. A command's name is read before an environment's, which was already true of an environment named for any other command.

## genesis pipeline-apply

The `pipeline-apply` command gives the pipeline its shape. It compiles a CI pipeline definition and, where the provider has one to set, deploys it to the CI platform.

```
genesis pipeline-apply [options]
```

`genesis repipe`, the v2 name for this command, is retired in 3.2 and refuses, naming `pipeline-apply` (see [The v2 commands retired in 3.2](#the-v2-commands-retired-in-32)).

`pipeline-apply` compiles the pipeline your repository configures and uploads it to the CI system that pipeline names, through `fly set-pipeline` where that system is Concourse. It prompts for confirmation before uploading unless you pass `--yes`. The configuration is the `pipeline:` section of `.genesis/config`, and the provider is read from `pipeline.provider.type` rather than from any flag.

There is no fallback to `ci.yml`. A repository whose `pipeline:` section is absent or not enabled has no pipeline to apply, and `pipeline-apply` says so instead of compiling anything. A repository that still carries a `ci.yml` with a top-level `pipeline:` key is refused earlier still, by a check that names the migration and exits `Genesis::Exit::CONFIG`, so no pipeline command reads that file.

A deployment root has one pipeline, so the command takes no layout. A layout name given as a positional argument, a leftover of `ci.yml`'s `layouts`, is accepted and ignored.

Under Concourse, an apply that will set the pipeline checks `fly` before it does anything else: that it can find your target for this Concourse and team, that `fly` is installed and meets `pipeline.provider.min_fly_version`, and that it is logged in at that target. Where it is not logged in, the apply stops there and gives you the `fly login` command to run. A dry run, and an apply given `--output-dir`, run no `fly` against the server and do not ask whether it is logged in.

The apply runs from `control`, committed and in step with the remote, and does its work in this order:

1. Writes the secrets it owns:
   - the pipeline's webhook token, where `pipeline.provider.git.webhooks` is on;
   - each tracked director's credentials, copied from the director's exodus record, where an environment sets `genesis.pipeline.track_bosh_configs`.
2. Checks every other `((name.key))` the pipeline references where Concourse will look for it, reporting each as found, missing or unverified, never with its value. A missing one refuses the apply.
3. Cuts the deployment branches.
4. Sets the branch rulesets and the GitHub push hook, where its GitHub token allows it. The token is the one `pipeline.source_control.api_token` names in the secrets store, or an HTTPS clone credential's password where that key is unset, or, where the store gives none, `GITHUB_AUTH_TOKEN`. Where the store gives one and `GITHUB_AUTH_TOKEN` is set as well, the apply asks the repository whether each has admin, and sets the rulesets and the hook with `GITHUB_AUTH_TOKEN` where it has admin and the stored token has not; it says so when it does. Everything else it asks of GitHub is asked with the stored token.
5. Writes the applied record.
6. Sets the pipeline.

Each write is reported as new, changed, or already in place, so a second run changes nothing that already stands.

### Options

`--yes` or `-y` skips the `fly set-pipeline` confirmation prompt. This is useful for automation.

`--dry-run` or `-n` generates the pipeline YAML and prints it to stdout without deploying to Concourse. Combine this with output redirection to save the generated YAML for review.

`--target` or `-t` names the fly target to apply through for this run (as shown by `fly targets`). A target is an entry in one operator's `~/.flyrc`, so none is read from `.genesis/config`, which names the Concourse by its `url` and `team` instead. Without `--target`, the target is this clone's own pin, set with `git config genesis.fly-target <target>` (in the clone's `.git/config`, never globally), or else the one `~/.flyrc` target whose URL and team are the configuration's. Two such targets are refused, naming both; none is refused with the `fly login` that makes one. The apply asks for the target before it writes anything.

`--paused` or `-P` leaves the pipeline paused when the apply ends, and `--unpaused` or `-U` leaves it unpaused, whatever state it was found in. The two together are a usage error. Without either, `pipeline.provider.pipeline_state_after_apply` decides: `paused`, `unpaused`, or `unchanged`, the default, which puts an existing pipeline back as it was found and leaves a new one paused, as Concourse creates it. The state is settled where the compiled pipeline changed nothing as well, so `-U` on a pipeline that is already set unpauses it. The apply ends by saying which state it left the pipeline in and what decided it.

`--output-dir` or `-o` writes compiled pipeline artifacts to a directory instead of deploying. This produces the pipeline YAML, an `ast.json` file containing the full AST, and any other provider output files.

`--skip-vault` reads and writes no vault. The secret check reports every reference unverified rather than found or missing, and neither the webhook token nor a director's credentials is written. It suits a local look at the generated YAML.

`--missing-secrets-ok` sets the pipeline even where a secret it references is found nowhere Concourse would look, as for a first apply whose secrets are published afterwards. The check's report is printed either way.

`--embed-mismatch-ok` applies although the Genesis embedded at control is not the one running the apply. Every task of the pipeline runs `.genesis/bin/genesis` from its branch, so under an automated provider the apply compares that file, at the control commit it reads, with its own binary. Where control embeds another version, a file no version can be read from, or none, the apply refuses before it writes anything and names the steps: `genesis embed`, a commit, and the push or pull request control takes. Another build of the same version is a warning. With the flag the apply warns and goes on, which is for a change that is the apply's own and no task's. A dry run reads the working tree and warns where a real apply would refuse.

`--rotate-webhook-token` replaces the pipeline's webhook token, and the GitHub hook that carries it, in the same run. It applies only where `pipeline.provider.git.webhooks` is on.

`--cleanup-orphans` removes what the pipeline left for each orphaned environment: one whose file has left control while its branch remains. Every apply reports these environments and what each left behind: its branch, its pull request branch and any open pull request, its protection ruleset and its records under the pipeline's vault mount. An environment that is still deployed is named with a warning; restore its file from its branch and run `genesis <env> terminate`, since the cleanup never touches a deployment. With this flag the apply asks before removing anything, unless `--yes` is given: it comments on and closes the open pull request, deletes the ruleset and both branches, and clears the records. A removal that fails, such as a ruleset the token cannot administer, is reported and the rest proceed. With `--dry-run` it says what it would remove.

`--debug-dir` writes intermediate compiler artifacts to a directory for debugging. The artifacts are numbered by compilation stage:

```
01-parsed.json        # Parser output
02-ast-source.json    # AST source representation (Genesis concepts)
03-pipeline.json      # Resolved generic pipeline (resource_types, resources, jobs, groups)
04-pipeline.dot       # Graphviz DOT source
05-description.txt    # Human-readable description
06-output-pipeline.yml # Final provider output
```

### Examples

Compile and deploy the pipeline:

```bash
genesis pipeline-apply
```

Preview what is generated without deploying:

```bash
genesis pipeline-apply --dry-run > pipeline.yml
```

Write all compiler artifacts to a directory for inspection:

```bash
genesis pipeline-apply --output-dir ./debug --skip-vault
```

Dump every intermediate stage of compilation:

```bash
genesis pipeline-apply --debug-dir ./stages --skip-vault
```

The provider is whichever type `pipeline.provider.type` names. Concourse is the only one Genesis can compile for today. The `github-actions` type validates and resolves on the CLI side, but it has no compiling class yet, so a repository set to it is told so rather than being given a pipeline. The `manual` type has no pipeline to set at all, and the command says which stage it skipped and exits successfully.

## genesis propagate

Walks the control branch forward and delivers each due commit to the deployment branches that are ready for it.

```
genesis propagate [options]
```

The run takes no environment argument. It walks control forward from every deployment branch's newest marker and routes each commit on its own, in control order. A commit is delivered to an environment when nothing upstream of it is still waiting to deploy the files that commit touches, and is held with its reason when something is. The run switches to the control branch inside its own session and leaves you on the branch you started on.

An environment's first delivery is different in one way: its branch has no marker to walk from, so it arrives as one commit holding every file that applies to the environment, as control holds them at the commit it is made at: the environment's own file, the files it inherits from, the kit, the configuration and whatever else it reads, however long ago each was last changed. The report says how many files that is. It is made at control's newest commit where nothing holds that commit. Where the environment ahead has not yet deployed a file the newest commit touches, the first delivery is made at the commit that environment has deployed, and the commits after it are held and delivered one at a time in later runs, as they are for any other branch:

```
  qa: propagated
    control@12f7977 "Bump shared ops"
      first delivery: the 13 files that apply to it, as control holds them here
    control@72907df "Bump shared ops again"  held
      H held by lab (ops/shared.yml), lab awaiting deployment
```

Before anything moves, the run reads the remote once and asks every question it depends on: your working tree, the remote itself, the applied record, control's standing against the remote, whether the pipeline is enabled, the provider, the pull request branches, every deployment branch's state, and the pull request reviews. Where any of them fails, it refuses once, naming every problem it found, at the most serious exit code among them, and nothing in your clone has moved, not even the remote-tracking refs. A question that cannot be answered because an earlier one failed, such as everything read from control when control has moved under you, is named as not checked. Only a run that finds nothing brings what it read into the remote-tracking refs, creates the branches it needs, and walks.

A pipeline that is not enabled is refused at `CONFIG`. Where `pipeline-apply` has applied it, the refusal is the disowned pipeline's; where it never has, the refusal names `pipeline.enabled`. A control branch whose configuration has no `pipeline` section is refused before the remote is read at all.

Where an environment delivers into a pull request, a run by hand reads and writes pull requests with the GitHub token the configuration names, read from the provider's secrets store: the one `pipeline.source_control.api_token` names, or an HTTPS clone credential's password. It says which path the token came from. `GITHUB_AUTH_TOKEN` serves where the configuration names none or the store gave none. A pipeline task is handed its token by the pipeline.

### Options

`--dry-run` or `-n` reports what each environment would receive, per control commit, and writes nothing. It asks the same questions and refuses the same way. It brings the remote-tracking refs up to what it read of the remote, so it previews exactly what a run would read, but it creates, resets, and fast-forwards no branch. Each move a run would make before it walks is named as one the preview assumes: an unpushed control commit, a marker-only commit a run would reset, a branch a run would fast-forward, and a branch a run would create. With control ahead of the remote, the preview reads the pipeline as your unpushed control has it. The preview switches no branch: it reads control's commits from git, so it runs from any branch, and a clone with no local control branch previews control as the remote has it. Because propagation delivers commits, a change in the deployment root must be committed, though not pushed, before a preview can show it; changes in other deployment roots of the same repository do not matter to it.

`--yes` or `-y` publishes without asking. The verified delta for every environment is shown either way.

`--force` propagates by hand under a pipeline that owns the work. At a terminal you are still asked to confirm, and outside one the refusal stands.

## genesis pipeline-status

Reports where every environment of this deployment root stands.

```
genesis pipeline-status [options]
```

Each environment carries one reading of whether what its branch holds has been deployed, and the routing the walk decided stands beside it, so this command and `genesis propagate` can never disagree about what is held and why.

The command reads the remote once and brings the remote-tracking refs for control and the deployment branches up to it. It creates no local branch, moves no branch you have, and leaves a pull request branch's remote-tracking ref where the last publish put it. It reports control as the remote holds it, whatever branch you stand on: every environment is read from control's own files, with the same load a propagate makes, never from your working tree, and an unpushed control commit is not in effect. Where the remote cannot be reached it fails at `TEMPFAIL`, naming the network, and `--no-refresh` is the way to report without it.

The command takes no lock, so it never makes a propagate fail. Where a propagate in this clone is running, it leaves the remote-tracking refs to that run, reads them as the run left them, and says the run is in progress. While that run stands on a deployment branch to deliver to it, your working tree has no deployment root to read, so the status refuses at `TEMPFAIL`, naming the run, and says to run it again once the run finishes or from another clone.

The review state of each pull request is read with the GitHub token the configuration names, from the provider's secrets store, or with `GITHUB_AUTH_TOKEN` where that gives none. With no token the report is still produced: the pull request column is read from each environment's proposed record and flagged as possibly outdated, and where the configuration named a token the store did not give, standard error says why.

### Options

`--no-refresh` reports from the remote-tracking refs this clone already has, without reading the remote. The header then says the report is stale, the routing summary and the divergence cell are marked unverifiable, and every reading that rests on those refs alone is qualified where it is printed. This is the only command that takes the option.

`--json` emits the canonical status record instead of the tree. The tree renders the same record, so the two never disagree.

## genesis pipeline-commit

Sends a change to control for review: it commits what you changed, pushes it to a pull request branch, and opens a pull request against control.

```
genesis pipeline-commit -m "Raise the qa instance count"
genesis pipeline-commit --dry-run
```

Run it where you made the change, on control or on a feature branch cut from it. It works whether or not `pipeline.source_control.control_requires_pr` is set.

**What is committed.** What you have staged, where you have staged anything. With nothing staged, it takes every change to a tracked file and every new file that is not ignored, across the whole repository, lists them, and asks before going on. Commits you already made on the branch, and that the remote's control does not have yet, go into the same pull request.

**The summary.** One line, from `-m` or asked for. It is the commit's subject, the pull request's title, and the name of the branch, which is pushed as `control-pr/<the-summary-in-dashes>`. With nothing left to commit and no `-m`, the newest commit's subject is used.

**The pull request's description** lists the changed files under the environment each belongs to, by the name of the file: `us.yml` belongs to `us-east` and `us-west`. It says where the change needs a `genesis pipeline-apply` once it is merged, which is when `.genesis/config` changes or an environment file's `genesis.pipeline` block does. It names files and never shows what is in them.

**Whose pull request it is.** Yours, always. It is opened with `GITHUB_AUTH_TOKEN` where that is set, and otherwise with the token the `gh` command line holds for the repository's host, which `gh auth login` gives it. Either way you are its author, and GitHub does not let an author approve their own pull request, so a second person still has to. The pipeline's own token, the one `pipeline.source_control.api_token` names, is never used for this: a pull request opened by the pipeline's account could be approved by the person who wrote the change. With neither token of yours, the command refuses before it writes anything, and says how to give it one. The push itself is always by your own git credentials, and the command reads nothing from the pipeline's secrets store.

**Before anything is written** the command fetches control and refuses where:

- your branch does not hold the tip of control on the remote. Pull first.
- the working tree fails the configuration checks, the ones `genesis pipeline-describe` runs. Nothing that would break the pipeline's shape is sent for review.
- there is nothing to send.
- no GitHub token of your own is to hand, from `GITHUB_AUTH_TOKEN` or from `gh`, or the repository's host is not GitHub.
- a pull request this command opened from your clone is still open. Your branch still carries that change, so a second branch pushed from it would hold both. Merge the first and pull, then run it again.

### After the merge

```
git pull --rebase origin control
```

Your branch still holds the commit you sent, and control now holds the same change under another hash. A rebasing pull sees that the two are the same change and drops yours, which leaves your branch level with control. Two things have to be true for that:

- The pull rebases. A plain merging pull keeps both copies.
- What was merged is what you pushed. A rebase merge is, and so is a squash of a single commit. A squash of several commits, or a change edited during review, is not, and the pull stops on a conflict. Reset your branch to the remote's control in that case.

### Options

`-m <summary>` gives the summary.

`-y` takes every change without asking.

`--dry-run` prints the files, the commit message, the branch and the pull request's text, and writes nothing.

## genesis pipeline-hold

Holds propagation to an environment until somebody releases it.

```
genesis prod pipeline-hold "waiting on the capacity report"
genesis pipeline-hold "freezing the fleet for the audit"
```

The reason is required. With an environment named it holds that one, and without one it holds every environment in the deployment root. While the hold stands, `genesis propagate` delivers nothing new to the environment and opens or updates no pull request, and everything already on the deployment branch stays deployable. The run's report and `genesis pipeline-status` both show `held, needs clearing` with the reason, whether or not anything is due.

A control commit can set the same hold for itself with a `Genesis-Stage: hold: <reason>` trailer, and the run writes the record when it delivers that commit, so the deploy of it finds the hold already standing. A commit whose gate the control branch has since released is delivered as an ordinary commit and sets no hold, because the reason travels with the gate and a released gate carries none.

## genesis pipeline-release

Clears the hold, so the next `genesis propagate` delivers to the environment again.

```
genesis prod pipeline-release
genesis pipeline-release
```

Releasing is a human act. No deploy clears a hold, and no flag does either. The record is deleted outright and no released-by fields are kept, so the release lives in the command's log line.

## genesis pipeline-graph

Compiles the pipeline and prints a Mermaid flowchart, or writes it to the file `--output` names. A file written inside the deployment root is an uncommitted change, which `pipeline-apply` refuses until it is committed.

```
genesis pipeline-graph
```

It replaces the retired `genesis graph`, which drew the v2 topology through Graphviz. It is a preview, as `pipeline-describe` describes.

## genesis pipeline-describe

Compiles the pipeline and prints an ordered environment progression with gate and trigger annotations.

```
genesis pipeline-describe
genesis pipeline-describe --from origin/control
```

It resolves the repository's own configuration out of files, so it holds no ref a refresh could make current and it takes no refresh flag. It replaces the retired `genesis describe`.

Like `pipeline-graph` and `pipeline-apply --dry-run`, it is a preview: it reads the deployment root's working tree, so a change can be checked before it is committed. Where that tree differs from control on the remote, a banner says how, one line per difference: uncommitted changes assumed committed, unpushed commits assumed pushed, commits on the remote the tree lacks, or a branch other than control assumed merged. `--from <ref>` previews any commit instead, such as `origin/control` for what a real apply would set now.

## genesis pipeline-diff

Compiles the pipeline and compares it against the live pipeline fetched through `fly get-pipeline`.

```
genesis pipeline-diff [options]
```

It shows each path that differs, through `spruce diff`, or reports that the two pipelines are identical; key order and how a null is spelled are never differences. Like `pipeline-describe` it is a preview: it compiles the working tree, and `--from <ref>` compiles a commit instead. `--target` or `-t` names the fly target for the run, found otherwise as `pipeline-apply` finds it, and `--skip-vault` skips vault connectivity when compiling.

## The Provider Job Controls

Three commands reach past the compiled pipeline to the jobs the provider is running. All three are Concourse-only today, all three take `--target` or `-t` and `--skip-vault`, and all three take an optional environment name.

`genesis pipeline-jobs [<env>] [--deploy] [--redeploy] [--notify] [--propagate]` queries `fly jobs` and displays the status of every job in the pipeline. Each environment is named once, in the pipeline's order, with its jobs under it by what they do, and the jobs that belong to no environment follow under `(pipeline)`:

```
  Environment  Job        Status     Notes
  -----------  ---------  ---------  ---------------------------------
  qa           deploy     running    last build failed
               redeploy   never run
  prod         deploy     queued     last build succeeded
               redeploy   paused     build running, last build errored
  (pipeline)   propagate  succeeded
```

The status is what the job is doing now:

| Status | The job |
|---|---|
| `paused` | is paused, whatever its builds are doing |
| `running` | has a build running |
| `queued` | has a build waiting to start |
| `succeeded`, `failed`, `errored`, `aborted` | is at rest, and this is how its last build ended |
| `never run` | has had no build |

The note is what the status leaves unsaid. A job that is running or queued notes how its last build ended, or `first build` where it has had none. A paused job notes the build it has in flight, if any, and then its last one. Pass an environment name to list that environment's jobs alone; a name the pipeline does not have is refused, naming the ones it has.

A pipeline is paused apart from its jobs, and while it is, none of them runs, whatever status each one shows. So the listing always says which it is: the header names the pipeline's state beside the target, `paused`, `unpaused` or `pause state unknown`. A paused pipeline is also said so above the table: `The pipeline is paused, so none of its jobs run.` Where `fly` can't say, a line above the table gives its reason, and the jobs are still listed.

The listing is narrowed by kind of job, with the words `pipeline-pause` and `pipeline-resume` also take:

| Option | Lists |
|---|---|
| `--deploy` | deploy jobs |
| `--redeploy` | redeploy jobs |
| `--notify` | notify jobs, which an environment that waits for a person has where the pipeline notifies |
| `--propagate` | the pipeline's own propagate job |

The first three are the named environment's, or every environment's where none is named. Given together, each kind named is listed: `genesis pipeline-jobs --deploy --propagate` is every deploy job and the propagate job. A kind the pipeline has no job of is refused, as it is for a pause, unless another kind named with it has some.

Where `fly` holds none of the jobs asked for, the listing says so. That is the pipeline `fly` holds being older than the one the repository describes, which `genesis pipeline-apply` sets.

`genesis pipeline-pause [<env>] [--deploy] [--redeploy] [--notify] [--propagate]` pauses jobs through `fly pause-job`, or the entire pipeline. An environment has a deploy job and a redeploy job, and a notify job where the pipeline notifies, and what is paused follows from what you name:

| Typed | Pauses |
|---|---|
| `genesis pipeline-pause` | the entire pipeline |
| `genesis pipeline-pause qa` | every job of `qa` |
| `genesis pipeline-pause --deploy` | the deploy job of every environment |
| `genesis pipeline-pause --redeploy` | the redeploy job of every environment |
| `genesis pipeline-pause --notify` | the notify job of every environment that has one |
| `genesis pipeline-pause qa --redeploy` | the redeploy job of `qa` alone |
| `genesis pipeline-pause --propagate` | the pipeline's propagate job, which stops propagation to every environment |

Given together, each kind named is paused. An environment the pipeline does not have, or a kind it has no job of, is refused, and nothing is paused. So is `--propagate` with an environment named, since there is one propagate job for all of them: `genesis pipeline-hold` stops propagation to one.

`genesis pipeline-resume [<env>] [--deploy] [--redeploy] [--notify] [--propagate]` takes the same forms and resumes through `fly unpause-job`. Resuming an environment's jobs leaves the pipeline as it is, and a job of a paused pipeline does not run, so where the pipeline is itself paused the command warns of it, and where it can't tell, it says so with `fly`'s reason. `genesis pipeline-resume` with nothing named resumes the pipeline.

These three are about the provider's jobs and not about propagation. To stop delivering to an environment, use `genesis pipeline-hold`, which is the one that `genesis propagate` and `genesis pipeline-status` both read.

## The v2 commands retired in 3.2

Three v2 commands sat outside the `pipeline-*` family. None of them works in Genesis 3.2, whose pipeline comes from the `pipeline` section of `.genesis/config` rather than `ci.yml`. Each stays registered only to refuse, whatever it is given, and to name its replacement, and its help says the same.

| v2 command | Use instead |
|---|---|
| `genesis repipe`, and its alias `genesis push` | `genesis pipeline-apply` |
| `genesis graph` | `genesis pipeline-graph`, a Mermaid flowchart rather than Graphviz |
| `genesis describe` | `genesis pipeline-describe` |

A script that called one of them stops with that pointer. A layout argument or `--config` has no counterpart, since a deployment root has one pipeline.

## Retired Pipeline Commands

Four commands once ran inside a legacy Concourse task. All four are retired and none of them runs any more. `genesis ci-pipeline-deploy` authenticated to Vault with AppRole credentials from the environment, loaded the Genesis environment, deployed it, and committed the state files back to the repository. `genesis ci-show-changes` asked the BOSH director what a deployment would change, so that a notification job could show an operator what was pending before they approved it. `genesis ci-generate-cache` wrote the cache of shared configuration that downstream environments used to watch, which the deployment branches replaced. `genesis ci-pipeline-run-errand` ran a BOSH errand after a deployment. Each of the four is still registered in `bin/genesis` so that dispatch refuses it by name, which makes a legacy pipeline fail loudly rather than deploy something inconsistent. They are described here, in one place, so that a reader who meets one in an old pipeline knows what it did.

## What landed after the MVP

`genesis pipeline-hold` and `genesis pipeline-release` are the first entries on this list, and they arrived after the MVP rather than with it. The MVP shipped the propagation hold's record path, the outcome words that carry a hold's qualifier, and the readers that report one, and it shipped no way to set or clear a hold by hand. Nothing else was rebuilt when they arrived.

## Code Path Summary

```mermaid
flowchart TD
    A[genesis pipeline-apply] --> H[Genesis::CI::Compiler::Parser]
    H --> I[Genesis::CI::Compiler::Validator]
    I --> S[Genesis::CI::Compiler::ScriptDiscovery]
    S --> J[Genesis::CI::Compiler::ASTBuilder]
    J --> K[Genesis::CI::Compiler::PipelineDescriptor]
    K --> L{pipeline.provider.type}
    L -->|concourse| M[Genesis::CI::Provider::Concourse]
    L -->|manual| P[Nothing to set]
    M --> Q[ProviderCompiler::Concourse]
    Q --> G[fly set-pipeline]
```
