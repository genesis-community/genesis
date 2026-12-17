# Configuration Reference

A v3 repository configures its pipeline in two places:

- **The repository's own settings** live in `.genesis/config`, under the `pipeline` key.
- **Each environment's settings** live in that environment's own file, under `genesis.pipeline`.

The schema is the contract. Every key a command reads is declared, and validation runs at configuration load for every command. A key the schema does not declare is refused by name rather than aliased. A retired key is refused naming what replaced it.

`.genesis/config` is generated. Change it with `genesis config --set <key> <value>` and `genesis config --unset <key>`, never by hand. That command validates the result it would write, and refuses to write one that does not load.

A repository that still carries a pipeline `ci.yml` has not moved to v3, and every pipeline command refuses it. Each `ci.yml` setting's v3 home, and the order of the move, are in the operator's migration guide, *Pipeline Migration: v2 to v3*.

## Per-environment `genesis.pipeline` keys

| Key | What it does |
|-----|--------------|
| `prior_env` | Names the environment this one follows. A change waits until that environment has deployed it, and the deploy is chained after that environment's. An environment with no `prior_env` takes control's commits without waiting on another |
| `require_pr` | Delivers to this environment through a pull request, from `<pr_prefix><env>/<type>` into the deployment branch. A reviewer approves and merges it. `genesis pipeline-apply` also requires a pull request on that branch |
| `manual` | The environment's deploy waits for a person to start it, as the section below states |
| `provider.tag` | The worker tag, or a list of tags, whose workers reach this environment's network. It goes on the steps that need that network: the environment's deploy, redeploy and notify tasks, and its director's BOSH config checks. Concourse only |
| `redeploy_cron` | One crontab string, or a list of them, in UTC. Accepted, but no schedule is emitted yet |
| `track_dependencies` | The deployments this one reads, declared so that the applied record and the staleness check know about them. No trigger is emitted yet |
| `track_bosh_configs` | Whether, or which, of the director's BOSH configs a Classic environment watches: `true` for cloud and runtime, or a list of `cloud`, `runtime` and `cpi`. A change notifies through the director's `notify-<bosh_env>-bosh-configs` job and triggers nothing. The key is refused on an OCFP environment, and `genesis pipeline-apply` copies the director's credentials for the check. See [BOSH config tracking](../../workflows/bosh-config-tracking.md) |
| `track_additional_files` | Extra paths for this environment's propagation set, relative to the deployment root, with `<env>` substitution and globs. It replaces `required_files` |
| `notifications` | Refused at load. Notifications are the repository's settings, in `pipeline.notifications` of `.genesis/config` |

The block is read merged, so a key written in a site file is inherited by every environment beneath it. A key written in the environment's own file wins over the one it inherits. Every key here shapes the pipeline, so each must resolve from the environment's own files: a `(( vault ))` value, a credhub variable, or a reference those files do not resolve is refused, naming the file that sets it.

The environment's director is `genesis.bosh_env`, outside the block, as for a deploy by hand. It also names the director's lock pool, `<bosh_env>-bosh`.

A key the block does not declare is refused by name, as unknown. That includes `notifications`, which is the repository's setting and never an environment's.

### `manual`

An environment's deploy waits for a person unless its file sets `manual: false`. That is the safe default: an environment added with nothing said of it does not deploy the moment its branch moves. A manual environment's deploy job takes `trigger: false` on its deployment branch's `get`: the pipeline fetches each delivery and waits for a person to start the job. With `manual: false` the job starts on each delivery. Where Slack is configured, its notify job posts what deploying the delivery would change. The Mermaid graph labels the environment `MANUAL`, and `genesis pipeline-status` reads the key.

An environment whose deploy waits for a person certifies nothing until that person acts, so the environments after it stay held meanwhile. `genesis pipeline-status` prints the reason as `awaiting its trigger` beside the environment that holds them.

The key is valid only where the provider emits a triggering resource, because a key about triggering says nothing where the provider emits no trigger at all. That ability has a name, `optional_git_triggers`, and every provider declares whether it has it:

- **Concourse** declares it true.
- **The manual provider** declares all six of its abilities false, because `genesis pipeline-apply` sets no pipeline at all under it. Nothing fetches, nothing triggers, and there is no `get` for the key to sit on, so an operator runs `genesis <env> deploy` by hand instead.
- **GitHub Actions** declares it false as well, until the class that emits for it is written.

Where the ability is absent the key is refused at configuration load, by name, and the refusal names the key, the provider, and the capability together. Writing `genesis.pipeline.manual` in an environment file of a repository that has its pipeline enabled and sits on the manual provider therefore fails every command, not only the pipeline ones. A key that cannot mean anything is better said out loud than accepted and dropped when the pipeline is emitted. A repository whose `pipeline.enabled` is false is not validated at all, so it carries the key with no refusal.

## The `pipeline` section of `.genesis/config`

```yaml
pipeline:
  enabled:   true                  # false by default; set it last
  name:      bosh                  # defaults to deployment_type
  provider:
    type:    concourse             # or manual (the default)
    url:     https://ci.example.com
    team:    platform
    # ... the provider's own keys, below
  source_control: { ... }
  vault:          { ... }
  locker:         { ... }
  shuttle:        { ... }
  notifications:  { ... }          # optional
  registry:       { ... }          # optional
  redeploy:       { ... }          # optional
  exodus_mount:       /secret/exodus/
  recreate_on_deploy: never
  unredacted:         false
```

`source_control`, `vault`, `locker` and `shuttle` are required wherever the provider sets a pipeline, which today is Concourse.

Every credential is named by a vault reference and never written in the file. The compiled pipeline turns each into a Concourse variable, `((path.key))`, which Concourse resolves from its own vault when a build runs. A *credential block* (`source_control.auth`, `vault.auth`, `registry.auth`) names a `type` and a `path`. Each component is then read from that path under its own name, or from its own `<path>:<key>` where it is stored under another name:

```yaml
auth:
  type:    approle
  path:    vault/approle             # role_id and secret_id, under those names
  role_id: vault/approle:approle_id  # or one component from elsewhere
```

### `pipeline.name`

The pipeline's name in its provider, which defaults to `deployment_type`. It is the Concourse pipeline `fly set-pipeline` sets, and the name of the deployments' group. Under Concourse it is also the pipeline scope of the secrets store. A pipeline must not take the name of a v2 pipeline that is still set, or the apply would overwrite it.

### `pipeline.provider`

`type` picks the provider: `manual` (the default), which sets no pipeline, or `concourse`. The Concourse provider's keys:

| Key | What it does |
|-----|--------------|
| `url`, `team` | The Concourse URL and team. Required. Each operator's own fly target is found by these, or given with `--target`; the block takes no `target` |
| `insecure` | Skip TLS verification with fly |
| `public` | Make every job's build log public. False by default |
| `show_all_group` | Add a last group, `all`, that lists every job. Concourse shows every job at once only where a pipeline has no groups, and this one always has some. False by default |
| `task.image`, `task.version` | The image every task runs in, by default `genesiscommunity/concourse:latest`. It needs git 2.34.1 or later. An image named here with a registry domain is taken as written; one with none is pulled from the host of `pipeline.registry`, where that is set |
| `task.privileged` | Environments whose deploy task runs privileged, such as a create-env director |
| `git.webhooks` | `true` puts a webhook token on every git resource, has propagate ask Concourse to check each branch it pushes, and has `genesis pipeline-apply` keep the token and a GitHub push hook. False by default |
| `git.check_every`, `git.control_check_every` | How often the deployment branches, and control, are polled: a Concourse duration (`30s`, `5m`, `1h`) or `never`. Concourse's default, 1m, where unset. With webhooks on, `1h` for the deployment branches keeps GitHub's traffic low |
| `secrets_store` | The vault Concourse resolves the pipeline's references from, where it is not the repository's own: `url`, `namespace`, `path_prefix` (default `/concourse`), `shared_path` (default `shared`, under the prefix; `""` where Concourse has none) and `insecure`. Unset, the store is the repository's vault under `/concourse` |
| `pipeline_state_after_apply` | The pause state `genesis pipeline-apply` leaves the pipeline in: `paused`, `unpaused`, or `unchanged`. `unchanged`, the default, puts an existing pipeline back as it was found and leaves a new one paused, as Concourse creates it. `--paused` or `--unpaused` says it for one run |
| `min_fly_version`, `fly_bin_path` | The lowest fly the pipeline may be set with, and which fly to run; `GENESIS_FLY_BIN` overrides the latter |
| `group_commits` | Deploy the tip of what arrived rather than each commit in turn. Only `true` is supported, and `false` is refused |

The block takes no `tagged`: each environment names its own workers with `genesis.pipeline.provider.tag`.

## pipeline.source_control

Says which repository the pipeline lives in and how CI reaches it. The block is read from the working tree's own `.genesis/config` rather than from control, because it says where control is, so it has to be known before control can be read.

```yaml
pipeline:
  source_control:
    repository: team/bosh-deployments
    # or, as its URL, on any host:
    #   repository: https://git.example.com/team/bosh-deployments.git
    #   repository: git@git.example.com:team/bosh-deployments.git
    pr_prefix:      pr/
    auth:
      type: ssh            # or https
      path: git            # private_key, or username and password
    api_token: github:token
    identity:
      name:  Genesis CI
      email: ci@example.com
```

`repository` names the repository, written as `owner/repo`, which means github.com, or as the repository's https or ssh URL, which carries its own host. Every form names one repository, so they are interchangeable. It can be left out where the clone's remotes leave no doubt which repository they point at.

`auth` is the clone credential every task clones and pushes with: an SSH deploy key with write access, read as `((<path>.private_key))`, or an HTTPS username and token, read as `((<path>.username))` and `((<path>.password))`. Use the repository's automation account, not a person's. The block takes no `auth.vault`; `path` names the secret.

`api_token` is the `path:key` of the GitHub token propagate opens pull requests with. It is needed wherever an environment sets `require_pr` and the clone credential is SSH, because GitHub's API takes no SSH key; with HTTPS auth the clone credential's password serves. It must belong to an automation account, because GitHub does not let a pull request's author approve it.

`genesis pipeline-apply`, `genesis propagate` and `genesis pipeline-status`, run by hand, act on GitHub with the same token: the one `api_token` names, or the HTTPS clone credential's password where `api_token` is unset. Each reads it from the provider's secrets store, where Concourse would. It is preferred to a `GITHUB_AUTH_TOKEN` in the operator's shell, because the token the repository names is known to be this repository's, where one in the shell may be there for another reason. The shell's is used only where the configuration names no token or the store gave none. The apply and propagate say which path the token came from, or that the shell's is acting and why; the status says nothing of a token it read. A pipeline task is handed the token by the pipeline and reads no store for it. Setting the branch rulesets needs Administration on the repository and the push hook needs Webhooks, so a token made for pull requests alone lets the apply read and warns for each thing it could not set; give the token those rights to have the one token do both. An operator who has admin can instead run the apply with their own token in `GITHUB_AUTH_TOKEN`: where the stored token has no admin on the repository and the shell's has, the apply sets the rulesets and the hook with the shell's, says that it did, and asks everything else with the stored token. Where both have admin, or neither has, the stored token sets them.

`identity` is the name and email every pipeline task commits under. It is optional: a task given none commits as `Concourse Bot <concourse@pipeline>`, as a v2 pipeline did, and a block that names one of the two takes the default for the other.

`control_branch` is `control`, and a different name is a break-glass setting only. `control_requires_pr` makes `genesis pipeline-apply` require a pull request on control too. `pr_prefix`, `pr/` by default, prefixes each pull request branch.

A `genesis propagate` with an environment that sets `require_pr` needs a GitHub token, the one the configuration names or `GITHUB_AUTH_TOKEN`, because what a reviewer decided is what decides whether that environment's pull request branch is rebuilt or left alone. Without one the run refuses before writing anything, naming the variable and those environments, and why the store gave no token where the configuration named one. `--dry-run` still runs, and says that a real run would refuse. A run by hand that takes the token from the store opens and updates pull requests as the automation account, as the pipeline's own does.

**Code owners.** GitHub decides who must approve a pull request from the `CODEOWNERS` file on the branch the pull request is opened against. A delivery to an environment that sets `require_pr` is a pull request into that environment's deployment branch, so Genesis puts the repository's `CODEOWNERS` file on that branch for you. There is nothing to configure: keep the file on control, and it follows.

- **Where the file is looked for.** Where GitHub looks, in its order: `.github/CODEOWNERS`, then `CODEOWNERS` at the top of the repository, then `docs/CODEOWNERS`. The first one found is the one delivered, at that same path.
- **Which branches get it.** The deployment branch of each environment that sets `require_pr`. An environment that takes deliveries directly has no pull request to approve, and does not get it.
- **When it arrives.** With each delivery. A change to `CODEOWNERS` alone starts no delivery, opens no pull request and starts no deploy; it reaches each branch with that environment's next delivery. A new deployment branch that `genesis pipeline-apply` creates starts with the file already on it.
- **Enforcement.** Where control holds a `CODEOWNERS` file, `genesis pipeline-apply` sets "Require review from Code Owners" on every branch it requires a pull request on, control included where `control_requires_pr` is set. Where control holds none, it does not. The apply says so, in a run and under `--dry-run`, and names each new branch that starts with the file.
- **The notice.** The Slack message for a pull request that propagate opens or updates ends "needs a code owner's review" once the deployment branch holds the file.

Two things to expect:

- A deployment branch that existed before you added `CODEOWNERS` gets the file with its next delivery, so that one pull request is still approved under the old rules. Run `genesis pipeline-apply` after adding the file, so the code owners' review is required from then on.
- A change of owners is judged by the old owners on each branch until that branch's next delivery merges.

Pull requests and branch protection are GitHub's API, and they are called on the repository's own host: `https://api.github.com` for github.com, and `https://<host>/api/v3`, GitHub Enterprise Server's API, for any other host.

Nothing is asked only to find out whether a host is GitHub. The answers to those calls say it, by the `X-GitHub-Request-Id` and `X-GitHub-Media-Type` headers GitHub puts on every answer. A host other than github.com is remembered in `~/.genesis/cache/github-hosts.yml`, with the GitHub Enterprise Server version it answered with. A host that answers without those headers is asked once more, and then refused, naming the host, the address asked and what came back.

Only a command that calls the API meets that refusal:

- `genesis pipeline-apply` with a token;
- a `genesis propagate` that opens a pull request;
- the pull request column of `genesis pipeline-status`, which says the host is not GitHub and goes on.

A repository on another kind of host still loads, and runs every command that calls no API. That means no environment setting `require_pr`, and `GITHUB_AUTH_TOKEN` unset where `genesis pipeline-apply` runs, which then skips the branch protection and says so.

The remote is not configured. A remote's name and its protocol are each cloner's own choice, made when they clone and before `.genesis/config` is there to read. So the remote Genesis reads, refreshes and publishes through is whichever of the clone's remotes points at the repository, under any name and any protocol:

- A clone with one remote uses it, unless its URL names a different repository.
- Where two remotes point at the repository, the one the control branch tracks is used.
- Where the remotes point at more than one repository and `repository` is unset, as with a fork beside the original, the configuration load refuses rather than guess, because a clone of a fork tracks the fork.

The block takes no `remote`: a configuration that sets `pipeline.source_control.remote` is refused, as any key the block does not declare is.

A remote whose URL cannot be matched to the repository, such as an internal mirror on another host, is pinned instead:

```
git config genesis.remote <remote>
```

For example, a clone whose `mirror` remote points at `https://git.corp.example/mirrors/bosh-deployments.git` runs `git config genesis.remote mirror`. The pin lives in the clone's own `.git/config`, never globally, so it is never committed and never cloned. A `genesis.remote` set with `git config --global` is ignored with a warning, because it would pin every repository on the machine.

The pin is read before the match and wins, and a pin naming a remote the clone does not have is refused rather than passed over. `genesis pipeline-describe` shows how the remote was found, `matched`, `pinned` or `derived`, and for a pin it names the clone's `.git/config` as where it lives. Remove the pin with `git config --unset genesis.remote`.

CI clones the repository by a URL composed from `repository` and `auth.type`: `git@<host>:<owner>/<repo>.git` for `ssh`, the default, and `https://<host>/<owner>/<repo>.git` for `https`. `uri` overrides it, for a host that cannot be reached that way.

## pipeline.vault

How every pipeline task logs in to the deployment vault, to read secrets, generate missing ones, and write exodus.

```yaml
vault:
  auth:
    type: approle                  # or token
    path: vault/approle            # role_id and secret_id
```

That is the whole block, and `auth` is required. A task logs in to the repository's own vault, the one its operators use, so where it is, is said once, by `secrets_provider` in the same file: its `url`, its `namespace`, whether TLS is verified (`insecure`), and whether the vault runs without strongbox (`strongbox: false`).

The block holds `auth` alone: `pipeline.vault.url`, `namespace` and `options` are each refused by name, as keys it does not declare. `secrets_provider` says where the vault is, its namespace, and its TLS and strongbox settings.

A repository with a pipeline has to name its vault. One with `pipeline.enabled: true` and no `secrets_provider.url` is refused when it is loaded, under the manual provider as under an automated one. Record the vault with:

```
genesis secrets-provider <safe-target>
```

That writes `secrets_provider` into `.genesis/config` and leaves every other key as it was.

Without it a repository is in legacy mode, where each command reads whichever vault `safe` targets on the machine it runs on. That is one operator's `~/.saferc`, not the repository, so two operators could run the same commit against two vaults, and a pipeline task, which has no `~/.saferc`, would have none. The pipeline's records, its holds and exodus all live in this vault, so it is said once, in the file every operator and every task reads.

For the same reason `genesis init --with-ci` cannot be combined with `--skip-vault`, and `genesis secrets-provider --clear` is refused while the pipeline is enabled.

The AppRole's policy and where its credentials are stored are in the operator's guide, *Pipeline Accounts and Permissions*.

## pipeline.locker

The locker behind the deploy locks. Locks are mandatory: every deploy and redeploy holds its own deployment's pool with `i-need-to-deploy-myself`, and a director's deploy holds that director's pool with `dont-upgrade-bosh-on-me`.

```yaml
locker:
  url:      https://locker.example.com
  username: locker
  password: ((locker/api.password))   # written in Concourse's own form
  ca_cert:  ((locker/api.ca_cert))
  skip_ssl_validation: false          # verify; the default is true
```

`skip_ssl_validation` is true unless you set it false, as it was under v2: the Concourse kit gives the locker a certificate for a name a pipeline does not reach it by, so a verifying client refuses it. Set it false, with `ca_cert`, where your locker's certificate matches its `url`.

## pipeline.shuttle

The object store behind each deployment's events and redeploy queue. `s3` is the one backend.

```yaml
shuttle:
  backend:  s3
  bucket:   genesis-pipelines
  region:   us-east-1
  endpoint: https://s3.example.com    # a non-AWS endpoint
  auth:     shuttle                   # access_key_id and secret_access_key, under those names
  tls_skip_verify: false
```

`auth` is a credential like the others. A path names the secret holding `access_key_id` and `secret_access_key` under those names. Where they are stored under other names, give each as `<path>:<key>`:

```yaml
shuttle:
  backend: s3
  bucket:  genesis-pipelines
  auth:
    access_key_id:     management-bucket:aws_access_key_id
    secret_access_key: management-bucket:aws_secret_access_key
```

A block may also name a `path` and one key, the other being read from the path. It has no `type`: the backend already says S3.

Each deployment `<env>-<type>` has three paths in the bucket: `<env>-<type>/deployed` and `<env>-<type>/redeployed`, the events its deploy and redeploy write, and `<env>-<type>/redeploy`, the queue its redeploy job takes requests from. A tool outside the pipeline asks for a redeploy by writing to that queue. `image` and `image_tag` choose the resource's image.

Another pipeline asks by declaring a `shuttle` resource of its own, under any name, on the same bucket and the queue's path, and putting to it:

```yaml
resources:
- name: ask-for-redeploy
  type: shuttle
  source:
    bucket: genesis-pipelines
    path:   <env>-<type>/redeploy
    region: us-east-1
    access_key_id:     ((shuttle.access_key_id))
    secret_access_key: ((shuttle.secret_access_key))

jobs:
- name: needs-a-redeploy
  plan:
  - put: ask-for-redeploy
    get_params: {wait: true}
```

With `wait`, the put does not finish until the redeploy has, and it fails if the redeploy failed, errored or was aborted. Each request has a redeploy of its own, in the order asked, so two that arrive together are both answered. A request written to any other path is never answered, and a put that waits on it does not end; give the put a `timeout` if that matters.

## pipeline.notifications

```yaml
notifications:
  style: inline                     # inline, parallel or grouped
  slack:
    webhook: slack:webhook          # path:key of the webhook URL
    channel: "#deployments"         # a legacy webhook only
    username: genesis               # a legacy webhook only
    icon: https://example.com/genesis.png
    mentions_on_failure: ["@oncall"]
```

`style` decides where a manual environment's notify job sits:

- **`inline`**, the default: its deploy offers only versions the notify job has seen.
- **`parallel`**: they stand side by side.
- **`grouped`**: the notify jobs move to a `notifications` group.

A Slack app's webhook fixes its channel, name and icon, so `channel`, `username` and `icon` are honoured only by a legacy webhook. Every message begins with an emoji naming its kind and links to its build. `email` is accepted and not emitted.

## pipeline.registry

The registry every image Genesis names by default is pulled through: each resource type's image, the default task image, and the default shuttle image.

```yaml
registry:
  uri: registry.example.com/dockerhub-mirror
  auth:
    type: basic
    path: registry                  # username and password
```

An image named in the configuration, `provider.task.image` or `shuttle.image`, is read by whether it names a registry domain, as Docker reads one: a first path segment with a dot or a port in it, or `localhost`.

- **With no domain,** it is pulled from the registry's host, the first segment of `uri`, with the registry's credentials. Under the `uri` above, `image-shared/genesis-task` is pulled as `registry.example.com/image-shared/genesis-task`. The host is used and not the whole `uri`, because the `uri` carries the path the default images are mirrored under and a named image has a path of its own.
- **With the registry's host as its domain,** it is taken as written and carries the registry's credentials.
- **With any other domain,** it is taken as written and carries none. `docker.io/someorg/image` is how a named image is pulled from Docker Hub with a registry set.

## pipeline.redeploy

```yaml
redeploy:
  enabled: true       # each environment's redeploy-<env> job, queue and event
  style:   inline     # beside each deploy, or grouped in one redeploys group
```

A redeploy runs `genesis <env> deploy --redeploy` against what the environment last deployed, on request: its button, or a request on its queue. With `enabled: false` there are no redeploy jobs, and an environment's `redeploy_cron` is refused.

## Other keys

| Key | What it does |
|-----|--------------|
| `exodus_mount` | The vault mount every pipeline record lives under, `/secret/exodus/` by default. Every environment's `genesis.exodus_mount` must resolve to it |
| `recreate_on_deploy` | `never` (the default), `redeploy-only` or `always`: which runs pass `--recreate` to BOSH. A deploy reads it itself, so it takes effect without an apply |
| `unredacted` | Print each deploy's manifest diff unredacted, as `CI_NO_REDACT`. A security risk; use it only to debug. Takes effect at the next `genesis pipeline-apply`. [When a deploy's diff is redacted](#when-a-deploys-diff-is-redacted), below, is what it does when false |

### When a deploy's diff is redacted

BOSH prints a diff of the manifest before it deploys, and a pipeline's build log is read by more people than the operator who would see it at a terminal. A deploy the pipeline runs has BOSH redact that diff when all three of these hold:

1. It runs in a pipeline's task.
2. The manifest it deploys, or the one last deployed, is not entombed.
3. `pipeline.unredacted` is not true.

Entombment, `genesis.entomb` in the environment file and on by default, puts the secrets a manifest reads from the vault into the director's CredHub and leaves references in their place. The diff of two entombed manifests shows none of their values, so it is printed as it is. `genesis.vaultify` on its own does not do this: a manifest that is vaultified and not entombed is redacted.

The diff shows the manifest last deployed beside the new one, so both have to be entombed. The deploy on which entombment is turned on, or off, is redacted, and so is one whose last deploy Genesis has no record of, a first deploy among them. The deploy after it is shown again.

| The last deploy | This deploy | `unredacted: false` | `unredacted: true` |
|---|---|---|---|
| Entombed | Entombed (`genesis.entomb: true`, the default) | shown | shown |
| Not entombed, or not known | Entombed | redacted | shown, secret values included |
| Either | Not entombed (`genesis.entomb: false`) | redacted | shown, secret values included |

Setting `unredacted` also shows the values in the report of pending changes that the notify job makes.

A deploy run by hand does not go by this key. It is redacted when its output is not a terminal, and `--redact` or `--no-redact` says which for one run.
