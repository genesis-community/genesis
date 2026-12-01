# Genesis CI Pipeline Documentation

Genesis includes a CI pipeline system that generates deployment automation for CI/CD platforms. A repository names the platform it uses under `pipeline.provider.type` in `.genesis/config`, and Genesis ships a Concourse provider that compiles and sets a pipeline, a GitHub Actions provider that validates its configuration but has nothing to emit yet, and a manual provider that sets no pipeline at all.

This documentation is split into two audiences:

## For Operators and Users

If you are an operator who wants to set up automated deployment pipelines for your Genesis environments, start here:

| Document | What It Covers |
|----------|----------------|
| [Getting Started](user/getting-started.md) | Configuring a pipeline in `.genesis/config` and the environment files, then applying and propagating |
| [Configuration Reference](user/configuration-reference.md) | The per-environment `genesis.pipeline` keys and every key of the `pipeline:` section |
| [Translating a v2 Layout](user/layout-dsl.md) | How a `ci.yml` layout's chains and `auto` directives become `prior_env` and `manual` |
| [Pipeline Section Configuration](user/multi-file-configuration.md) | The `pipeline:` section of `.genesis/config`, and the one override file that sits beside it |
| [CLI Commands](user/cli-commands.md) | `genesis propagate` and the `pipeline-*` commands |
| [Branches and Commands](user/branches-and-commands.md) | Which branch each command expects, the conditions a feature branch has to meet, and the two flags that target the deployed commit |

### Operations Notes

These are written to be printed or handed to an operations team. Each is an HTML page with a PDF rendering of it beside it.

| Document | What It Covers |
|----------|----------------|
| [Pipeline Configuration Reference](operations/pipeline-config-reference.html) ([PDF](operations/pipeline-config-reference.pdf)) | Every key an operator sets for a pipeline, in `.genesis/config` and in the environment file, on one sheet: its type, default, allowed values, and when it is required |
| [Pipeline Migration: v2 to v3](operations/pipeline-v2-to-v3-migration.html) ([PDF](operations/pipeline-v2-to-v3-migration.pdf)) | The cutover from a `ci.yml` pipeline, key by key and secret by secret |
| [Pipeline Accounts and Permissions](operations/pipeline-accounts-and-permissions.html) ([PDF](operations/pipeline-accounts-and-permissions.pdf)) | The identities a pipeline acts as, where their credentials are stored, and what each must be allowed to do |
| [New Pipeline: Expected First Runs](operations/pipeline-first-runs.html) ([PDF](operations/pipeline-first-runs.pdf)) | What a newly applied pipeline does on its first runs, and which refusals are expected |
| [Pipeline Branches and Commands](operations/pipeline-branches-and-commands.html) ([PDF](operations/pipeline-branches-and-commands.pdf)) | Which branch each command works on, which Genesis runs it, and the options that change either for one run or switch the pipeline off for it, with diagrams |

## For Developers

If you are contributing to the Genesis CI compiler or writing a new CI platform provider, start here:

| Document | What It Covers |
|----------|----------------|
| [Architecture Overview](dev/architecture.md) | System design, module relationships, and data flow |
| [Compiler Pipeline](dev/compiler-pipeline.md) | The six-stage compilation process in detail |
| [AST and PipelineDescriptor](dev/ast-and-descriptor.md) | The two-layer AST design and how generic pipelines are built |
| [Writing a Provider](dev/writing-a-provider.md) | How to implement a new CI platform provider |
| [Legacy Bridge](dev/legacy-bridge.md) | How `Legacy.pm` interoperates with the modern compiler |
| [Module Reference](dev/module-reference.md) | Every Perl module, its role, and its public API, on both the compiler side and the propagation side |
