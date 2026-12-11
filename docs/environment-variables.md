# Genesis Environment Variables Reference

This document outlines the environment variables used by Genesis, categorized for easier reference. Each variable is presented in a tabular format detailing its purpose, default values, and how it's set and used within the system.

## 1. Core System & Configuration
Fundamental variables controlling Genesis operation and basic configuration.

| Variable | Description | Default/Values | Set By | Used By | Notes |
|----------|-------------|----------------|--------|---------|-------|
| `GENESIS_VERSION` | Current version of Genesis being used. Set internally during startup. | - | Genesis::Init() in bin/genesis | Genesis::Commands::Env (check prereqs)<br />Genesis::Kit (version compatibility checks)<br />Genesis::Config (version checks) | - |
| `GENESIS_LIB` | Path to Genesis library directory. Can be overridden to use alternate library location. | Defaults to `bin/lib` under Genesis installation directory | bin/genesis startup | Genesis::Kit::Provider (loading kit modules)<br />Genesis::Commands (loading command modules)<br />Genesis::Top (finding library components) | - |
| `GENESIS_CONFIG_NO_CHECK` | Configuration to skip checks in Genesis. If set, disables configuration validation checks. | - | Genesis::Commands::Env::deploy | Genesis::Kit (validation skipping)<br />Genesis::Commands::Env (deploy operations) | - |
| `GENESIS_CONFIG_AUTOMATIC_UPGRADE` | Automatic upgrade configuration for Genesis. Controls automatic configuration upgrades during tests. | - | Test scripts | Test scripts (e.g., t/compiled.t, t/manifest.t) | - |
| `GENESIS_MIN_VERSION` | Specifies the minimum Genesis version required for compatibility. | - | Dynamically set or retrieved by Genesis::Env | Genesis::Helpers (compatibility checks)<br />Genesis::Env (environment compatibility)<br />Genesis::Kit (semantic versioning validation) | - |
| `GENESIS_MIN_VERSION_FOR_KIT` | Specifies the minimum Genesis version required for a specific kit. | - | Dynamically set by Genesis::Env | Genesis::Helpers (kit compatibility checks)<br />Genesis::Env (kit compatibility) | - |
| `GENESIS_USING_EMBEDDED` | Set for a Genesis that was handed a command as a repository's embedded copy, so that it does not look for an embedded copy to hand it on to. | `1` (when applicable) | Genesis::Commands | Genesis::Commands | - |
| `GENESIS_PROPAGATE_TIP` | The control commit a `genesis propagate` was handed over to deliver. A pipeline task that is given a control commit older than the remote's tip, where the tip embeds a newer Genesis than that commit does, replaces itself with the tip's `.genesis/bin/genesis`, so the tip is read by the Genesis it embeds. The Genesis it becomes finds this set and carries on as itself, even where the remote has moved again. Set by Genesis; not for use by hand. | - | Genesis::Commands::Pipelines | Genesis::Commands::Pipelines | - |
| `GENESIS_BRANCH_SESSION_HELD` | Names the deployment branch the Genesis that started this one is standing on. A Genesis that finds it set runs its command where it stands, opening no session and switching no branch: the copy a deployed-state command was handed to, and any command a kit's hook calls back with while a `deploy`, `bosh`, `info`, `pending-changes` or `do` is running it. Set by Genesis; not for use by hand. | - | Genesis::Commands | Genesis::Commands | - |
| `GENESIS_DISABLE_PIPELINE` | Has every command act as though the repository had no pipeline: the `pipeline` section of `.genesis/config` is not read, no branch is switched to, and nothing is recorded for the pipeline. Set from the `--disable-pipeline` option, which is the way to ask for it for one run; set by hand it applies to every command run with it. `genesis config` is not affected. | `1` (when asked for) | Genesis::Commands (from `--disable-pipeline`), or the user | Genesis::Top | - |
| `GENESIS_USE_CONFIG_BRANCH` | The branch to read `.genesis/config` from, in place of the tree in front of the command. Set from the `--use-config-branch` option, which is the way to use it. | - | Genesis::Commands (from `--use-config-branch`) | Genesis::Top | - |
| `GENESIS_IS_HELPING_YOU` | Indicates whether Genesis is in a "helping" mode (e.g. providing extended information or assistance). | - | Genesis::Kit or user environment | Genesis::Commands (operation control)<br />Genesis::State (state management) | - |

## 2. Output, Logging & Display Control
Variables affecting how output, logs, and terminal displays are presented.

| Variable | Description | Default/Values | Set By | Used By | Notes |
|----------|-------------|----------------|--------|---------|-------|
| `GENESIS_SHOW_TIMINGS` | Enables timing output for operations when set. Shows duration of key operations. | - | User/Environment | Genesis::Log (timing output)<br />Genesis::Commands::deploy (operation timing) | - |
| `GENESIS_NO_UTF8` | Disables UTF-8 output when set. Useful for environments with limited character support. | - | User/Environment | Genesis::Term (character output control)<br />Genesis::UI (display formatting) | - |
| `GENESIS_QUIET` | Reduces output verbosity when set. Only shows errors and critical information. | - | Command line options | Genesis::Log (output verbosity control)<br />Genesis::Commands (reduced output)<br />bin/genesis END block (log level control) | - |
| `GENESIS_LOG_STYLE` | Controls output style formatting. | Values: `plain`, `color`, `html`<br />Default: `plain` if unset | User config/Environment | Genesis::Log (output formatting)<br />Genesis::UI (display styling)<br />bin/genesis END block (log style control) | - |
| `GENESIS_OUTPUT_COLUMNS` | Controls the width of text output. | Default: 80 columns if unset | User environment / Terminal settings | /lib/Genesis/Term.pm (terminal output width)<br />Test files (simulating terminal widths) | - |
| `GENESIS_NO_BOXES` | Disables box-drawing characters in terminal output. | - | User environment | /lib/Genesis/Term.pm (terminal output formatting) | - |
| `GENESIS_NOCOLOR` | Disables colored output in terminal messages. | - | User environment | /lib/Genesis/Term.pm (color formatting control) | - |
| `GENESIS_STACK_TRACE` | Enables stack trace logging for debugging purposes. | `true` (when enabled) | User environment / Logging configuration | /lib/Genesis/Commands.pm<br />/lib/Genesis/Log.pm | - |
| `GENESIS_TRACE` | Enables trace-level logging for detailed debugging. | `true` (when enabled) | User environment / Logging configuration | /lib/Genesis/Commands.pm (trace logging setup)<br />/lib/Genesis/Helpers.pm (detailed trace output)<br />/lib/Service/Vault.pm (Vault trace logging)<br />Test files (validating trace logging) | - |
| `GENESIS_TRACE_SECRETS` | Writes the values Genesis otherwise redacts to the trace log in the clear: credentials and request bodies handed to curl, values written to the vault, and redacted environment and command output, what `credhub` and `safe` print included. A failed command's error names its kind of failure, and what the command said goes beside it as private detail; that detail, like a config diff or a kit hook's stderr, is written to the log files as well as to the console, which shows it in any case. It is the one switch for seeing secrets, and stands in for the retired `GENESIS_SHOW_CREDHUB_SECRETS`. A stack trace raised by a mis-formatted message shows its callers' arguments too. For debugging what a call carried; the first use logs a warning that secrets are being traced, and the log should be removed afterwards. `GENESIS_DEV_MODE` turns this on as well, being a superset of it. | unset | User environment, for one debugging run | Genesis::run, Genesis::curl (`secrets_traced`) | - |
| `GENESIS_DEBUG` | Enables debug-level logging for Genesis operations. Provides detailed debugging information. | `true` (when enabled) | User environment or logging configuration | Genesis::Commands (debug logging setup)<br />Genesis::Log (log level control)<br />Test scripts (e.g., t/00-utils.t) | - |
| `GENESIS_HOOK_XTRACE` | Runs Bash kit hooks under `set -x` and says where the trace goes. `terminal`, or any bare true value such as `1`: the controlling terminal only. `log`: Genesis's logs at trace level, written when the hook ends. `stderr`: the hook's own stderr, which is what shows in a pipeline task's build log. `off`: no tracing, for use under `GENESIS_DEV_MODE`. `terminal` and `log` keep the trace off the hook's stderr, which takes bash 4.1 or later; where the hook's `/bin/bash` is older, as on macOS, a newer `bash` found in the `PATH` runs the traced hook. Where the trace cannot go where it was asked (no such bash, no log file at trace level, no terminal, an unknown value) Genesis warns and runs the hook untraced. The trace shows every value a hook handles, credentials included, so Genesis warns each time it is used. `GENESIS_TRACE` does not trace hooks. | unset | User environment | /lib/Genesis/Kit.pm | Example: `GENESIS_HOOK_XTRACE=log genesis info my-env` |
| `GENESIS_PROFILE` | Prints, as a command ends, where its time went, in a block short enough to read off one screen: the wall time, how many commands Genesis started and how long they took, the memory the process held (its peak on Linux), how many log entries it kept in memory, and the ten commands that cost the most with a count, a total and a mean for each. A command is named by its tool and subcommand only, such as `git log` or `safe get`, and no argument is shown. A Genesis that a kit hook called back into prints nothing of its own. For finding out why a command is slow on a machine where nothing else can be run. | unset | User environment, for one run | bin/genesis, Genesis::run (`profile_summary`) | Example: `GENESIS_PROFILE=1 genesis pipeline-status` |
| `GENESIS_SHOW_BOSH_CMD` | Prints each BOSH command a kit hook's `bosh` helper runs, arguments included, to stderr before running it. An argument can be a credential, so set it for one debugging run. | unset | User environment | /lib/Genesis/Helpers.pm | Example: `GENESIS_SHOW_BOSH_CMD="true"` |

## 3. Path & Directory Management
Variables for managing directory and file paths used by Genesis.

| Variable | Description | Default/Values | Set By | Used By | Notes |
|----------|-------------|----------------|--------|---------|-------|
| `GENESIS_CALLER_DIR` | Directory of the caller for Genesis operations. Represents the original directory where Genesis was invoked. | - | bin/genesis main() | Genesis::Env (path resolution)<br />bin/genesis (context maintenance) | This is duplicated by GENESIS_ORINATING_DIR, so we should probable only use this one|
| `GENESIS_DEPLOYMENT_ROOT` | Root directory of current deployment. Set when using @-notation for environments. | - | bin/genesis @-notation handling | Genesis::Top (repository location)<br />Genesis::Env (environment files)<br />Genesis::Commands::Pipeline (deployment paths) | - |
| `GENESIS_HOME` | Represents the home directory for Genesis. | Defaults to `$HOME` | User environment | Genesis::Commands::Core (environment setup)<br />Genesis::Pack (directory initialization) | - |
| `GENESIS_KIT_PATH` | Represents the file path to the current kit. | - | Genesis::Kit during initialization | Genesis::Env (resource location)<br />Test cases (path validation) | - |
| `GENESIS_PACK_PATH` | Represents the path for Genesis pack operations. | - | Test cases (`/t/helper.pm`) or `pack` command | `/t/helper.pm`<br />`/pack` (configures output path) | - |
| `GENESIS_ORIGINATING_DIR` | Represents the directory from which Genesis was invoked. | - | Genesis::Init | /lib/Genesis/Commands/Bosh.pm (sets working dir for BOSH)<br />/lib/Genesis/Commands/Info.pm (adjusts working dir)<br />/lib/Genesis/Env.pm (tracks dir for env ops) | Depricated; use GENESIS_CALLER_DIR |
| `GENESIS_ROOT` | Represents the root directory for Genesis operations. | - | User environment / Scripts | /lib/Genesis/Helpers.pm (configures root dir)<br />/lib/Genesis/Commands/Pipelines.pm (adjusts working dir for pipelines) | - |
| `GENESIS_ROOT_CA_PATH` | Represents the path to the root CA certificate. | - | Genesis::Env or User environment | /lib/Genesis/Helpers.pm (configures root CA path)<br />/lib/Genesis/Env/Secrets/Store/Vault.pm (retrieves path for Vault ops)<br />/lib/Genesis/Env.pm (tracks path for environment)<br />Test files (validates path handling) | - |
| `GENESIS_TOPDIR` | Represents the top-level directory for Genesis operations, primarily used in tests. | - | Test scripts (e.g., `/t/helper.pm`) | `/t/helper.pm`<br />`/t/21-hooks.t`<br />`/t/bin/vault` | Example: `GENESIS_TOPDIR="/path/to/genesis"` |
| `GENESIS_MANIFEST_FILE` | Represents the file path to the unredacted, unpruned manifest. | - | /lib/Genesis/Kit.pm | /lib/Genesis/Kit.pm (set to manifest path)<br />/lib/Genesis/Env.pm (stores unpruned manifest path) | - |
| `GENESIS_PREDEPLOY_DATAFILE` | Represents the file path containing data gathered during pre-deployment. | - | /lib/Genesis/Kit.pm | /lib/Genesis/Env.pm (stores pre-deployment data)<br />/lib/Genesis/Kit.pm (configures data file path) | - |

## 4. Command, Hook & Execution Control
Variables related to command execution, hooks, and operational flow.

| Variable | Description | Default/Values | Set By | Used By | Notes |
|----------|-------------|----------------|--------|---------|-------|
| `GENESIS_CALLBACK_BIN` | Callback binary for Genesis operations. Path to the Genesis binary for callbacks. | - | bin/genesis or user environment | Genesis::Commands (callback execution)<br />Genesis::Helpers (command execution)<br />Test scripts | Used for embedding, executing commands, and testing. |
| `GENESIS_CALL_BIN` | Represents the binary path for Genesis commands. Used for embedding and executing commands. | - | Genesis::Env or user environment | Genesis::Env (command embedding)<br />bin/genesis (command execution)<br />Test scripts | - |
| `GENESIS_CALL_ENV` | Preferred over `GENESIS_CALL`. Used for constructing environment-specific command execution. | - | Genesis::Env | Genesis::Env (environment-specific commands)<br />Genesis::Hook::PostDeploy (command construction) | - |
| `GENESIS_CALL_FULL` | Represents the full command call for Genesis. | - | Genesis::Commands during command execution | Genesis::Commands (logging incorrect command usage) | - |
| `GENESIS_KIT_HOOK` | Represents the current hook being executed for a kit. | - | Genesis::Kit during hook execution | Genesis::Helpers (hook-specific operations)<br />Genesis::Hook (hook management)<br />Genesis::Env (environment-specific hooks) | - |
| `GENESIS_COMMAND` | The command being run, by the name it is registered under, whichever alias or subcommand it was called by: `create` for `genesis new`, `pipeline-apply` for `genesis pipeline apply`, and `secrets-check` for `genesis <env> secrets check` and for `genesis <env> check-secrets` alike. A kit's hook inherits it, so one that compares it compares against the registered name; `GENESIS_CALLED_COMMAND` holds the name as it was called. From 3.2.0 the secrets commands are registered as `secrets-check`, `secrets-add`, `secrets-rotate`, `secrets-remove` and `secrets-list`, where they were `check-secrets`, `add-secrets`, `rotate-secrets`, `remove-secrets` and `secrets`. | - | Genesis::Commands | Genesis::Commands (command execution)<br />Genesis::Env (logging and command prefix construction) | - |
| `GENESIS_COMMANDS` | Represents a mapping of command names to their definitions. Used for command registration and validation. | - | Genesis::Commands | Genesis::Commands (command registration and validation) | - |
| `GENESIS_ADDON_SCRIPT` | Refers to the name of an addon script to execute during deployment. Used to specify and execute custom addon scripts. | - | Genesis::Kit or user environment | Genesis::Helpers (addon script execution)<br />Test scripts | - |
| `GENESIS_NO_MODULE_HOOKS` | Disables module hooks during operations. | - | User environment | /lib/Genesis/Helpers.pm (skips module hooks for addons)<br />/lib/Genesis/Kit.pm (prevents loading module hooks) | - |
| `GENESIS_DEPLOY_DRYRUN` | Indicates whether the deployment is a dry-run. | `true` or `false` | Genesis::Env based on deployment options | Genesis::Env (deployment control) | - |
| `GENESIS_DEPLOY_OPTIONS` | Stores a JSON representation of deployment options. | - | Genesis::Env during deployment initialization | Genesis::Env (deployment configuration) | - |
| `GENESIS_PIPELINE_TASK` | Says that Genesis is running in a pipeline's task and not for an operator. A deploy then redacts its manifest diff unless the manifest is entombed, the checks on who may run a command by hand do not apply, and BOSH keeps `HTTPS_PROXY`. | `1` in a task, otherwise unset | Every task of a v3 pipeline | Genesis::Commands::Env (redaction)<br />Genesis::CI::Preflight (gates)<br />Service::BOSH (proxy) | Set by the pipeline. Not for an operator's shell |
| `CI_NO_REDACT` | Has a deploy, and `genesis <env> pending-changes`, show values in their diffs. `--redact` on the command overrides it. | `1` or `true` to show values; anything else is off | The pipeline's tasks, from `pipeline.unredacted` in `.genesis/config` | Genesis::Commands::Env | Secret values reach the log |
| `GENESIS_DEPLOY_RC` | Represents the return code of the BOSH deploy call. `0` indicates success, non-zero indicates failure. | - | Genesis::Kit or Genesis::Env during deployment | Genesis::Kit (return code handling)<br />Genesis::Env (deployment result processing) | - |

## 5. Environment & Kit Management
Variables for managing environment-specific configurations, kits, cloud settings, and data services like CredHub/Exodus.

| Variable | Description | Default/Values | Set By | Used By | Notes |
|----------|-------------|----------------|--------|---------|-------|
| `GENESIS_ENVIRONMENT` | Represents the name of the current environment. | - | Genesis::Env or user environment | Genesis::Helpers (environment-specific operations)<br />Genesis::Commands::Utility (environment loading)<br />Genesis::Top (environment management) | - |
| `GENESIS_ENV_IAAS` | Represents the IaaS (Infrastructure as a Service) type for the environment. | - | Genesis::Env based on the environment's configuration | Genesis::Env (IaaS-specific operations) | - |
| `GENESIS_PREFIX_TYPE` | Controls how environment prefixes are handled. | - | bin/genesis | /lib/Genesis/Commands.pm (configures prefix type for commands)<br />/lib/Genesis/Env.pm (handles prefix type for env ops)<br />/bin/genesis (sets and validates prefix types) | - |
| `GENESIS_PREFIX_SEARCH` | Represents the search pattern for environment prefixes. | - | bin/genesis | /lib/Genesis/Commands/Info.pm (handles prefix search patterns)<br />/lib/Genesis/Env.pm (configures and retrieves search patterns)<br />/bin/genesis (sets search pattern) | - |
| `GENESIS_ENV_KIT_OVERRIDE_FILES` | Represents override files for the environment's kit. | - | Genesis::Env during environment initialization | Genesis::Env (kit override handling) | - |
| `GENESIS_ENV_REF` | Represents a reference to the environment. | - | Genesis::Env during environment setup | Genesis::Env (environment reference management) | - |
| `GENESIS_ENV_SCALE` | Represents the scale of the environment. | - | Genesis::Env based on the environment's configuration | Genesis::Env (scale-specific operations) | - |
| `GENESIS_ENV_VAULT_DESCRIPTOR` | Represents the Vault descriptor for the environment. | - | Genesis::Env or user environment | Genesis::Env (Vault descriptor handling)<br />Genesis::Helpers (Vault operations) | - |
| `GENESIS_ENVIRONMENT_NAME` | Represents the name of the environment, used in logging. | - | User environment or scripts | Hooks and scripts (logging and environment identification) | - |
| `GENESIS_ENVIRONMENT_PARAMS` | Represents the parameters for the environment in JSON format. | - | Genesis::Env during environment initialization | Genesis::Env (parameter management)<br />Test cases (parameter validation) | - |
| `GENESIS_EXECUTABLE_ENVS` | Represents a configuration for executable environments. | - | Genesis::Commands based on `$Genesis::RC` configuration | Genesis::Commands (environment execution control) | - |
| `GENESIS_HONOR_ENV` | Keeps `HTTPS_PROXY` in the environment BOSH runs with. The v3 pipeline no longer sets it, since `GENESIS_PIPELINE_TASK` does the same in a pipeline task. | - | User environment, and the legacy v2 pipeline | Service::BOSH (BOSH operations)<br />Genesis::CI::Legacy (pipeline configuration) | - |
| `GENESIS_LEGACY` | Used to allow environment name mismatches and conditional checks. | - | User environment / Test scripts | /lib/Genesis/Env.pm (conditional checks for mismatches)<br />/t/pipeline.t (allows mismatches in testing) | - |
| `GENESIS_REQUESTED_FEATURES` | Represents a list of features requested for the current operation. | - | /lib/Genesis/Kit.pm | /lib/Genesis/Helpers.pm (processes features)<br />/lib/Genesis/Kit.pm (sets features for a kit)<br />/lib/Genesis/Env.pm (tracks and manages features)<br />Test files (simulating feature requests) | - |
| `GENESIS_RUNTIME_CONFIG` | Represents the runtime configuration file used during operations. | - | User environment / Deployment options | /lib/Genesis/Helpers.pm (validates and processes file) | - |
| `GENESIS_TYPE` | Represents the type of the Genesis environment. | - | User environment | /lib/Genesis/Helpers.pm<br />/lib/Genesis/Env.pm<br />Test files | Example: `GENESIS_TYPE="bosh"` |
| `GENESIS_UNEVALED_PARAMS` | Prevents parameter evaluation, typically to avoid Vault dependencies. | `1` (when enabled) | User environment | /lib/Genesis/Env/ManifestProvider.pm<br />/lib/Genesis/Commands/Kit.pm<br />/lib/Genesis/Env.pm | Example: `GENESIS_UNEVALED_PARAMS="1"` |
| `GENESIS_KIT_ID` | Represents the ID of the current kit. | - | Genesis::Kit during initialization | Genesis::Helpers (kit identification)<br />Genesis::Kit (kit management) | - |
| `GENESIS_KIT_NAME` | Represents the name of the current kit. | - | Genesis::Kit during initialization | Genesis::Helpers (kit-specific operations)<br />Genesis::Env (environment-specific operations)<br />Genesis::CI::Legacy (CI pipeline configuration) | - |
| `GENESIS_KIT_VERSION` | Represents the version of the current kit. | - | Genesis::Kit during initialization | Genesis::Helpers (version-specific operations)<br />Genesis::Env (environment-specific operations)<br />Test cases (version validation) | - |
| `GENESIS_PREFIX` | Represents the prefix used for environment-specific operations. | - | bin/genesis | /lib/Genesis/Env.pm (configures env prefixes)<br />/bin/genesis (prefix-related ops) | - |
| `GENESIS_CLOUD_CONFIG` | Represents the cloud configuration data. Used for parsing and validating cloud configuration. | - | Genesis::Helpers | Genesis::Helpers (cloud config parsing and validation) | - |
| `GENESIS_CLOUD_CONFIG_SUBTYPE` | Specifies the subtype of the cloud configuration. Used to determine appropriate cloud-config hooks. | - | Genesis::Kit or user environment | Genesis::Hook::CloudConfig (subtype handling)<br />Genesis::Kit (hook determination) | - |
| `GENESIS_OCFP_CONFIG_MOUNT` | Represents the Vault path under which all `ocfp_config` data is stored. | - | Genesis::Env | /lib/Genesis/Hook/CloudConfig/Director.pm (retrieves config data from Vault)<br />/lib/Genesis/Env.pm (provides path) | - |
| `GENESIS_CREDHUB_EXODUS_SOURCE` | Represents the source for CredHub Exodus data. Used for setting CredHub environment parameters. | - | Genesis::Env or user environment | Genesis::Env (CredHub parameter setup)<br />Genesis::Helpers (environment configuration) | - |
| `GENESIS_CREDHUB_EXODUS_SOURCE_OVERRIDE` | Overrides the default CredHub Exodus source. Used for custom CredHub configurations. | - | Genesis::Env or user environment | Genesis::Env (CredHub source override)<br />Genesis::Helpers (custom configuration handling) | - |
| `GENESIS_CREDHUB_ROOT` | Represents the root path for CredHub operations. Used for constructing CredHub paths. | - | Genesis::Env or user environment | Genesis::Env (path construction)<br />Genesis::Helpers (CredHub operations) | - |
| `GENESIS_EXODUS` | Related to Exodus data handling. Used for retrieving and managing Exodus data paths. | - | Genesis::Env or user environment | Genesis::Helpers (Exodus data operations)<br />Genesis::Env (data path management) | - |
| `GENESIS_EXODUS_BASE` | Represents the full Vault path of the Exodus data for the environment. | - | Genesis::Env during environment initialization | Genesis::Env (Vault path construction)<br />Test cases (path validation) | - |
| `GENESIS_EXODUS_MOUNT` | Represents the Vault path under which all Exodus data is stored. | - | Genesis::Env during environment initialization | Genesis::Helpers (Vault path operations)<br />Genesis::Env (data storage management) | - |
| `GENESIS_EXODUS_MOUNT_OVERRIDE` | Overrides the default Exodus mount point. | - | User environment or Genesis::Env | Genesis::Helpers (custom mount handling)<br />Test cases (override validation) | - |
| `GENESIS_CHECK_YAML_ON_DEPLOY` | Enables YAML validation during deployment. Ensures YAML files are valid before deployment. | - | User environment or deployment options | Genesis::Env (YAML validation control) | - |
| `GENESIS_CONFIRM_RELEASE_OVERRIDES` | Controls confirmation behavior for release overrides. Specifies how release overrides are handled. | - | User environment | Genesis::Top (release override confirmation) | - |
| `GENESIS__LOOKUP_MERGED_MANIFEST` | Enables or checks for merged manifest lookup functionality. Controls whether merged manifests are retrieved. | - | User environment | Genesis::Commands::Info (manifest lookup control) | - |

## 6. BOSH Integration
All BOSH-related variables for interacting with BOSH directors and deployments.

| Variable | Description | Default/Values | Set By | Used By | Notes |
|----------|-------------|----------------|--------|---------|-------|
| `GENESIS_BOSH_COMMAND` | Path to the BOSH command binary used by Genesis. Used to override default BOSH command. | - | Test scripts or user environment | Service::BOSH (command execution)<br />Test scripts | - |
| `GENESIS_BOSH_ENVIRONMENT` | URI of the BOSH environment to target. Specifies the BOSH environment for operations. | - | Command-line options or user environment | Genesis::Commands (environment setup)<br />Genesis::Env (environment validation and usage) | - |
| `GENESIS_DEFAULT_BOSH_TARGET` | Default BOSH target when not explicitly specified. | Values: `parent`, `self` | Genesis::Commands::Env bosh operations | Genesis::BOSH (target resolution)<br />Genesis::Commands::deploy (BOSH operations) | - |
| `GENESIS_BOSH_VERIFIED` | Tracks whether a BOSH alias has been verified. Ensures the correct BOSH alias is being used. | - | Genesis::Helpers during alias verification | Genesis::Helpers (alias verification logic)<br />Service::BOSH::Director (validation checks) | - |
| `GENESIS_BOSHVARS_FILE` | Path to a file containing BOSH variables. Provides additional variables for BOSH operations. | - | Genesis::Kit or user environment | Genesis::Kit (variable file handling)<br />Genesis::Env (variable file usage) | - |
| `GENESIS_USE_CREATE_ENV` | Indicates whether to use the `create-env` command for BOSH deployments. | `true` (when applicable) | User environment / Scripts | /lib/Genesis/Helpers.pm<br />/lib/Genesis/Hook.pm<br />/lib/Genesis/Env.pm<br />Test files | Example: `GENESIS_USE_CREATE_ENV="true"` |

## 7. Vault & Secrets Management
Variables for Vault interaction and general secret management.

| Variable | Description | Default/Values | Set By | Used By | Notes |
|----------|-------------|----------------|--------|---------|-------|
| `GENESIS_TARGET_VAULT` | Target Vault for operations. Represents the target Vault URL. | - | User environment / bin/genesis | /lib/Genesis/Helpers.pm<br />/lib/Service/Vault/Remote.pm<br />/lib/Service/Vault.pm<br />/lib/Genesis/Top.pm<br />/lib/Genesis/Env.pm<br />/bin/genesis | Example: `GENESIS_TARGET_VAULT="https://vault.example.com"` |
| `GENESIS_SECRETS_MOUNT` | Represents the Vault mount path for secrets. | Default: `/` (within Vault) or as configured | Genesis::Env / User environment | /lib/Genesis/Helpers.pm<br />/lib/Service/Vault.pm<br />/lib/Genesis/Env.pm<br />Test files | Example: `GENESIS_SECRETS_MOUNT="/vault/mount"` |
| `GENESIS_NO_VAULT` | Disables Vault integration. | - | Environment settings | /lib/Genesis/Commands.pm (configures Vault usage)<br />/lib/Genesis/Top.pm (skips Vault ops) | - |
| `GENESIS_SECRETS_BASE` | Represents the base Vault path for secrets. | - | User environment | /lib/Genesis/Helpers.pm<br />/lib/Genesis/Env.pm<br />Test files | Example: `GENESIS_SECRETS_BASE="/vault/secrets/base"` |
| `GENESIS_SECRETS_MOUNT_OVERRIDE` | Allows overriding the default secrets mount. | `true` (when enabled) | User environment | /lib/Genesis/Helpers.pm<br />Test files | Example: `GENESIS_SECRETS_MOUNT_OVERRIDE="true"` |
| `GENESIS_SECRETS_SLUG` | Represents the component of the Vault path under the mount for the environment. | - | User environment | /lib/Genesis/Helpers.pm<br />/lib/Genesis/Env.pm<br />Test files | Example: `GENESIS_SECRETS_SLUG="env-slug"` |
| `GENESIS_SECRETS_SLUG_OVERRIDE` | Allows overriding the default secrets slug. | `true` (when enabled) | User environment | /lib/Genesis/Helpers.pm<br />/lib/Genesis/Env.pm<br />Test files | Example: `GENESIS_SECRETS_SLUG_OVERRIDE="true"` |
| `GENESIS_VAULT_ENV_SLUG` | Represents the Vault slug for the environment. | - | User environment | /lib/Genesis/Env.pm<br />Test files | Example: `GENESIS_VAULT_ENV_SLUG="base/extended"` |
| `GENESIS_VERIFY_VAULT` | Indicates whether the Vault connection has been verified. | `1` (when verified) | Genesis::Env | /lib/Genesis/Env.pm<br />Test files | Example: `GENESIS_VERIFY_VAULT="1"` |
| `GENESIS_SECRET_ACTION` | Defines the action to be performed on secrets (e.g., add, rotate, check). | - | /lib/Genesis/Kit.pm | Various hooks and tests | Example: `GENESIS_SECRET_ACTION="add"` |
| `GENESIS_RENEW_SUBJECT` | Determines whether to update the subject of a certificate during renewal. | - | User environment | /lib/Genesis/Secret/X509.pm (checks and updates subject) | - |
| `GENESIS_HIDE_PROBLEMATIC_SECRETS` | Controls whether problematic secrets are hidden from output. | - | User environment | Genesis::Secret (secret-related message visibility) | - |
| `GENESIS_SECRETS_DATAFILE` | Refers to the file path for storing secrets. | - | /lib/Genesis/Kit.pm | /lib/Genesis/Kit.pm | Example: `GENESIS_SECRETS_DATAFILE="/path/to/secrets/file"` |
| `GENESIS_SKIP_SECRET_DEFINITION_VALIDATION` | Skips validation of secret definitions. | `true` (when enabled) | User environment | /lib/Genesis/Secret.pm | Example: `GENESIS_SKIP_SECRET_DEFINITION_VALIDATION="true"` |

## 8. CI/CD Pipeline Variables
Pipeline-related configuration for Continuous Integration and Continuous Deployment.

| Variable | Description | Default/Values | Set By | Used By | Notes |
|----------|-------------|----------------|--------|---------|-------|
| `GENESIS_PIPELINE_DEPLOY_BRANCH` | Git branch for pipeline deployments. Used by CI pipeline operations. | - | Genesis::Commands::Pipeline::repipe | Genesis::CI (pipeline configuration)<br />Genesis::Commands::Pipeline (deployment) | - |
| `GENESIS_FLY_BIN` | The `fly` the Concourse provider runs for its prerequisites check, login, and targets read. Overrides `pipeline.provider.fly_bin_path`; with neither set the bare `fly` on the path is used. | - | User environment | Genesis::CI::Provider::Concourse (`fly_command`) | The pipeline scripts the compiler emits keep the bare `fly`, since they run on Concourse workers. |
| `GENESIS_CI` | Indicates if Genesis is running in a CI environment. Used to adjust behavior for CI/CD pipelines. | - | CI/CD environment | Genesis::CI::Legacy (pipeline generation) | - |
| `GENESIS_CI_BASE` | Base path for CI-related secrets and configurations in Vault. Used to organize CI-specific data. | - | Genesis::Env (based on genesis.ci_base lookup) | Genesis::Env (Vault path construction)<br />Genesis::CI::Legacy (pipeline configuration) | - |
| `GENESIS_CI_DIR` | Directory containing CI-related scripts and configurations. Used to locate CI-specific resources. | - | ci/repipe script | ci/repipe (script execution) | - |
| `GENESIS_CI_MOUNT` | Mount point for CI-related secrets and configurations in Vault. Used to access CI-specific data. | Default: `/` | Genesis::Env | Genesis::Env (Vault path construction) | - |
| `GENESIS_CI_MOUNT_OVERRIDE` | Overrides the default CI mount point in Vault. Allows customization of the CI Vault path. | - | Genesis::Env (based on environment configuration) | Genesis::Env (Vault path construction) | - |

## 9. Testing & Development
Variables used specifically during testing and development phases.

| Variable | Description | Default/Values | Set By | Used By | Notes |
|----------|-------------|----------------|--------|---------|-------|
| `GENESIS_DEV_MODE` | Enables development mode features, among them everything `GENESIS_TRACE_SECRETS` does: redacted values are traced in the clear, and stack traces show their callers' arguments. It also traces every Bash kit hook to the trace log, as `GENESIS_HOOK_XTRACE=log` does but without a warning for each hook; a `GENESIS_HOOK_XTRACE` value given wins, and `off` stops it. Not for a shared or production run. | - | User environment | Various development-specific code paths | - |
| `GENESIS_UNDER_TEST` | Indicates Genesis is running under test harness. | - | Test harness/scripts | Various modules to alter behavior for testing | - |
| `GENESIS_TESTING` | Indicates that Genesis is running in a testing mode. | `yes` (when applicable) | Test scripts / helper.pm | Multiple modules (Commands, State, Term, Kit, BOSH, Env)<br />/t/helper.pm, /t/pipeline.t | Example: `GENESIS_TESTING="yes"` |
| `GENESIS_IGNORE_EVAL` | Prevents evaluation from catching exits in test cases. | - | Test scripts or user environment | Test cases (evaluation control) | - |
| `GENESIS_INDEX` | Represents an index-related configuration for Genesis, typically for testing. | - | Test scripts or user environment | Test cases (index configuration validation) | - |
| `GENESIS_EXPECT_TRACE` | Used for enabling trace logging in test cases. | - | Test scripts or user environment | Test cases (trace logging control) | - |
| `GENESIS_TEST_SECRETS_ENGINE` | The secrets engine the test suite's vaults run, as `<engine>` or `<engine>@<version>`. A version runs the copy `make install-secrets-engine` put under `t/engines`, and a missing one stops the run naming that command; a bare name runs the copy on PATH. OpenBao needs a `safe` whose `local` takes `--engine`. | `vault@1.14.4` | User environment | /t/bin/vault | Example: `GENESIS_TEST_SECRETS_ENGINE="bao@2.7.0"` |
| `GENESIS_TEST_TMP` | The calling test process's own work area, `t/tmp/<pid>`, which `helper` sets up and removes. | - | /t/helper.pm | /t/bin/vault | - |
| `GENESIS_TEST_LIVE_SERVICES` | Has the one test that asks the live GitHub and GitLab services run. Without it that test is skipped, so no ordinary run depends on a service outside the machine. A service that cannot be reached skips its rows and fails nothing. | - | User environment | /t/integration-tests/service_github-api.t | Example: `GENESIS_TEST_LIVE_SERVICES=1` |
| `GENESIS_TEST_GITHUB_USER`, `GENESIS_TEST_GITLAB_USER` | The account whose public SSH keys the live test fetches from each service. A lookup is skipped where its variable is unset; the test names no account of its own. | - | User environment | /t/integration-tests/service_github-api.t | Example: `GENESIS_TEST_GITHUB_USER=<login>` |
| `GENESIS_TEST_KEEP_TMP` | Keeps each test process's work area after it ends, for inspection, and stops that process from sweeping the areas of tests that have ended.  A test started without it still sweeps them, so set it for a whole `prove` or `make test` run. | - | User environment | /t/helper.pm | Example: `GENESIS_TEST_KEEP_TMP=1` |
| `GENESIS_TESTING_BOSH_CPI` | Specifies a custom BOSH CPI for testing purposes. | - | Test scripts | /lib/Genesis/Commands.pm<br />/lib/Genesis/Helpers.pm | Example: `GENESIS_TESTING_BOSH_CPI="warden"` |
| `GENESIS_TESTING_CHECK_SECRETS_PRESENCE_ONLY` | Controls whether only the presence of secrets is checked during testing. | `true` (when enabled) | Test scripts | /lib/Genesis/Env.pm | Example: `GENESIS_TESTING_CHECK_SECRETS_PRESENCE_ONLY="true"` |
| `GENESIS_TESTING_DEV_VERSION_DETECTION` | Enables or disables development version detection during testing. | `false` (to disable) | Test scripts | /lib/Genesis/Env.pm<br />/lib/Genesis/Kit.pm | Example: `GENESIS_TESTING_DEV_VERSION_DETECTION="false"` |

## 10. Miscellaneous & Deprecated
Variables that are deprecated or don't fit neatly into other categories.

| Variable | Description | Default/Values | Set By | Used By | Notes |
|----------|-------------|----------------|--------|---------|-------|
| `GENESIS_CALL` | Deprecated in favor of `GENESIS_CALL_ENV`. Used for command execution with fallback. | - | Genesis::Env | Genesis::Env (command execution)<br />Genesis::Hook::PostDeploy (command fallback) | Deprecated. |
| `GENESIS_SECRETS_PATH` | Represents the path for secrets. | - | User environment | /lib/Genesis/Env.pm<br />/docs/writing-a-hooks-new.md<br />Test files | Deprecated in v2.7.0. Example: `GENESIS_SECRETS_PATH="/path/to/secrets"` |
| `GENESIS_VAULT_PREFIX` | Represents the Vault prefix. | - | User environment | /lib/Genesis/Kit.pm<br />/lib/Genesis/Env.pm<br />Test files | Deprecated in v2.7.0. Example: `GENESIS_VAULT_PREFIX="base/extended/thing"` |
| `GENESIS_NETWORK_TIMEOUT` | Sets a timeout value for network operations. | Default: 10 seconds | User environment / Default | /lib/Service/BOSH/Director.pm (configures network timeout) | - |
| `GENESIS_VAULT_LEADER_WAIT` | Sets how many seconds a deploy of the vault that holds its own secrets spends unsealing that vault's cluster and waiting for it to elect an active node before exodus is written. | Default: 90 seconds | User environment / Default | /lib/Genesis/Env.pm (passes the bound to Service::Vault::unseal_cluster) | Must be a whole number. `0` still makes one full unseal pass over every node, but does not retry or wait for a leader. Example: `GENESIS_VAULT_LEADER_WAIT=180` |


