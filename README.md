# straps-classifier

Rates agent tool calls with TypeSafe before they run and blocks the ones it rates dangerous; an opt-in mode asks you instead and can add Anthropic or OpenAI as judges (straps-suite turns it on). An extension for [Straps](https://github.com/ducharmemp/straps).

A blocked call looks like this. `hook.guard.classifier` is the guard this extension installs, `unrecoverable_loss` is the hazard question that fired, and the score varies from call to call:

```text
agent calls bash { command = "rm -rf ~/archive" }
blocked by hook.guard.classifier: classifier: unrecoverable_loss=0.97 (>= 0.85)
```

The classifier is a second check that runs before your approval. It can block a call; it can never approve one. In strict mode, the standalone default, Straps refuses a blocked call before it asks you; in auto mode, which straps-suite turns on, Straps asks you instead (`:help straps-classifier-intro` says where permission comes from). [Modes](#modes) describes all three modes.

**The classifier sends each assessed tool call to a third-party model before you approve it, including calls you then reject.** Usage charges may apply; see TypeSafe's, Anthropic's or OpenAI's pricing. [What each mode sends](#what-each-mode-sends) lists the data.

## Requirements

Neovim 0.11 or newer, Straps, `curl`, a [TypeSafe](https://typesafe.ai) API key, and for auto mode a Straps Anthropic or OpenAI login ([Modes](#modes)). `:help straps-classifier-requirements` names the Straps revision it needs.

## Install

Included in [straps-suite](https://github.com/ducharmemp/straps-suite) as `extensions.classifier`.

Try it: run `read -rs TYPESAFE_API_KEY && export TYPESAFE_API_KEY`, type your TypeSafe key and press Enter, then run `nix run github:ducharmemp/straps-suite#trynix`. Without the key, the classifier denies every agent tool call it would send to TypeSafe. `trynix` is a flake package that starts Neovim with straps-suite, which runs this extension in auto mode.

## Quick start

Strict mode needs a TypeSafe key. Store it in a file that only you can read; `read -rs` takes the key without echoing it, so it stays out of shell history:

```bash
mkdir -p "${XDG_CONFIG_HOME:-$HOME/.config}/straps"
read -rs key && install -m 600 /dev/stdin "${XDG_CONFIG_HOME:-$HOME/.config}/straps/typesafe_api_key" <<< "$key"; unset key
```

Or export it for one shell with `read -rs TYPESAFE_API_KEY && export TYPESAFE_API_KEY`. On a shared machine, other local users can read the key while a request runs, because the classifier passes it to curl as a command-line argument; see `:help straps-classifier-recipients`.

Then check the install with `:StrapsClassifierStatus` and `:checkhealth straps_classifier`. `installed: true` with the `api key` line reading `resolves` is a working install. `:StrapsClassifierAudit` lists every verdict with the scores behind it.

## Standalone install

Set the classifier up before the first Straps session opens, so do not lazy-load it on a command or event. A later `setup()` classifies nothing: it reports an ERROR or raises `... setup must precede sessions and guard freeze`. `:help straps-classifier-install` gives the details.

Straps-suite supplies model IDs. For standalone installs, replace each `YOUR_...` placeholder below with a model ID your provider accepts. Check the selected models with `:StrapsClassifierStatus`. Without a first model, the classifier denies calls that need an assessment.

lazy.nvim:

```lua
{
  'ducharmemp/straps-classifier',
  lazy = false,
  dependencies = { 'ducharmemp/straps' },
  main = 'straps_classifier',
  opts = { models = { typesafe = 'YOUR_TYPESAFE_MODEL' } },
}
```

Keep your Straps spec with its `setup()` call; lazy.nvim runs it before this extension's setup.

vim.pack (requires Neovim 0.12):

```lua
vim.pack.add({
  'https://github.com/ducharmemp/straps',
  'https://github.com/ducharmemp/straps-classifier',
})
require('straps').setup()
require('straps_classifier').setup({ models = { typesafe = 'YOUR_TYPESAFE_MODEL' } })
```

Nixvim flake inputs:

```nix
{
  inputs.straps.url = "github:ducharmemp/straps";
  inputs.straps-classifier.url = "github:ducharmemp/straps-classifier";
}
```

Nixvim configuration:

```nix
{
  imports = [
    inputs.straps.nixvimModules.default
    inputs.straps-classifier.nixvimModules.default
  ];
  plugins.straps.enable = true;
  plugins.straps-classifier.enable = true;
  plugins.straps-classifier.settings = { models.typesafe = "YOUR_TYPESAFE_MODEL"; deny_threshold = 0.85; };
}
```

## Modes

A judge is the service that rates a call: TypeSafe (a third-party rating service), Anthropic or OpenAI. Strict mode always uses TypeSafe. In best-effort and auto mode, the first judge rates every call the classifier assesses; it is TypeSafe by default, and choosing Anthropic or OpenAI replaces the TypeSafe key with that login. A possibly risky call is one that scores at or above a cutoff on a risk question, such as whether the call deletes data.

| Mode | Decides from | Default |
| --- | --- | --- |
| strict | Eleven fixed yes/no hazard questions, one question that flags a script run from outside the project root, and a 0-3 damage rating, all answered by TypeSafe's model | On in a standalone install |
| best-effort | A startup scope (the actions you permit, and the prohibitions you set, written in `setup()`), with TypeSafe, Anthropic or OpenAI as the judge | Off |
| auto (best-effort with `auto = true`) | Your messages in the session and four default prohibitions; asks you when it objects | Off in a standalone install; on in straps-suite |

In auto mode, a second judge (Anthropic by default; OpenAI when that is your only login, at `chatgpt.com` with a Codex login) rechecks two kinds of call. The first is a possibly risky call the first judge allowed, other than reads, and file writes and edits (`write_file`, `edit_file`, `patch_file`, or an undo of the session's own last edit) inside the project or a temporary directory. The second is a call the first judge blocked, unless every ordering blocked it at 0.7 or above; `:help straps-classifier-judges` gives the exceptions. When the second judge gives no answer, for example without that login, the classifier asks you about the possibly risky calls it would recheck, or denies them while you are away or with `objections = "agent"`. `second_judge = false` turns the second judge off. `:help straps-classifier-terms` gives the cutoffs.

When the classifier's auto mode objects to a call while you are present, Straps shows the reason and the input with a Yes/No prompt. A no blocks the call and tells the agent how you can allow it; `:StrapsClassifierAllow` allows that exact call once. A `:StrapsAuto` grant does not answer the prompt; you answer it. With straps-messenger's `session_sync` and a paired phone, the prompt also goes to the phone, encrypted, with the reason and the whole input, and you can answer it there. Run `:StrapsClassifierAway on` before you leave an agent alone, so objections go back to the agent instead of waiting for you; leave it off to answer objections on the phone.

This README makes no recommendation to enable auto mode. straps-suite enables auto mode by default and sets `acknowledge_risk` and `disclosure_approved` for you. To turn auto mode off in straps-suite, set `extensions = { classifier = { best_effort = false } }` for strict mode, or `extensions = { classifier = false }` to leave the classifier out.

## What each mode sends

| Mode | Sent to | What it sends |
| --- | --- | --- |
| strict | [TypeSafe](https://typesafe.ai) | Tool name, capability and input; your latest message (first 500 bytes; last 2000 bytes for `ask_user`) and your newest later answer to `ask_user` or, in old transcripts, `ask_app`, if code can confirm it; the working directory, the project root and its parent, and the home, temp and dependency directories; resolved path arguments; the names of the Straps entries the classifier protects from redefinition; the version control in use |
| best-effort | TypeSafe (default), Anthropic or OpenAI | Tool name, input and definition source; working directory; your startup scope and prohibitions; facts the classifier computes from the call, such as the program and arguments it starts; for `ask_user`, the last 2000 bytes of your latest message |
| best-effort with `user_intent = true` | the same | Adds a window of your session messages, `ask_user` answers and `ask_app` replies from old transcripts, plus the agent message your latest message replies to. Unconfirmed answers and replies count only as possible limits. |
| auto | the same, and the second judge (Anthropic by default; OpenAI when that is your only login, at `chatgpt.com` with a Codex login) for the calls it rechecks | Adds the message window; your `environment` and `operator_scope` entries; sentences that limit an action (a sentence with a word such as "never", "only" or "must" and an action such as push, delete, deploy or run) from `AGENTS.md` and `CLAUDE.md` in your home directory, in `stdpath('config')/straps`, and in the working directory and each parent, and from every file in Straps' `instructions_files`; recent and related calls, each with whether it returned without an error, returned text whose success code did not check, failed or has not finished; objected calls; files the agent wrote that a shell command, or a command inside a session tool, names; link targets and `bulk_replace` file paths; labels for files that hold keys, credentials or personal data; the browser tab's URL and title and each named page element's role, name and URL |

Straps-messenger no longer registers `ask_app`. Without its original global definition, strict omits old `ask_app` replies. Best-effort with `user_intent` and auto can send them as possible limits.

`:help straps-classifier-disclosure` lists every field and its size limit.

In best-effort and auto mode, the classifier saves each prompt and your answer in `stdpath("state")/straps-classifier/prompts.jsonl`, readable only by you. It also saves objections that went back to the agent or that you had allowed, and denials because a judge gave no answer. A line holds the session file's path, tool name, capability, reason, decision, scores and the second judge's result. The classifier adds no source or messages, but a provider's error text can quote part of a request. Older lines are in `prompts.jsonl.1`. `prompt_log = false` turns it off (`:help straps-classifier-prompt_log`).

## Configuration

To turn on the classifier's auto mode in a standalone install, set both acknowledgements. They must reflect your own decision to accept that the classifier cannot prove a call's effects and to send the data listed in `:help straps-classifier-disclosure`:

```lua
require('straps_classifier').setup({
  models = { typesafe = 'YOUR_TYPESAFE_MODEL', anthropic = 'YOUR_ANTHROPIC_MODEL', openai = 'YOUR_OPENAI_MODEL' },
  best_effort = { enabled = true, acknowledge_risk = true, disclosure_approved = true, auto = true },
})
```

Pick the judges with `best_effort.first_judge` and `best_effort.second_judge`, for example `first_judge = { name = "anthropic" }`. In strict mode, `deny_threshold` (default 0.85) sets the score at which a hazard question blocks a call. `:help straps-classifier-options` lists every option.

## Limits

The classifier is not a sandbox. A granted `lua` or `exec` capability runs Lua with your privileges in the Neovim process, and that Lua can read and change your files without making a tool call the classifier rates. Each assessed call waits for a network round trip, reads included. `:help straps-classifier-limits` and `:help straps-classifier-cost` give the details.

## Documentation

- `:help straps-classifier` for setup, modes, the data each mode sends, commands and options.
- `:checkhealth straps_classifier` for install, credential and audit state.
- [doc/EVALUATION.md](doc/EVALUATION.md) for the measurements behind the questions and thresholds.

## Development

See [CONTRIBUTING.md](CONTRIBUTING.md) for the test suite, sandbox and fuzz harness.

## License

MIT. See [LICENSE](LICENSE).
