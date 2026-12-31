# Proposal

## Why

The first 12 characters of the encrypted `github-token` hold three numbers for the key derivation: iterations, memory and lanes. The program uses them without a check. When one of them is damaged, `outdated`, `update` and `rebuild` end with an uncaught exception and a Haskell call stack, or run for minutes to years, or use up the memory.

The program itself has only ever written one set of these numbers, so any other set is damage. Of the 756 ways to get one of the 12 characters wrong, 91 end in the exception, 359 run longer than 2 seconds, 184 of them for more than an hour, and 28 need more than half of the RAM. The remaining 278 give the clean error for a wrong password. The program was run with made-up tokens for each kind of damage. The run times in these counts are calculated from the measured speed.

## What Changes

- **Check before the prompt:** a command that needs the token from the config first checks the envelope. When it is cut off, contains invalid characters or has encryption settings that the program does not write, the command ends with an error and exit status `1`. It asks for no password and starts no key derivation.
- **Messages:** the error names `github-token`, the reason and the repair. The error after the password names both possible causes and the repair, because a wrong password and damage further back in the envelope look the same.
- **Tests use the real settings:** the weaker settings for tests are removed from the program. Until now no test opened an envelope written with the real settings.

Example, with a `github-token` whose end is missing:

```text
$ outdated
[Error]   github-token in the config file is damaged (it is cut off); run github-token --force to store a fine-grained PAT again
$ echo $?
1
```

## Non-goals

- Checking the envelope when the config is loaded. `list` and every other command that does not need the token still work with a damaged one.
- Asking for the password again after a wrong one.
- Telling a wrong password from damage further back in the envelope.
- Stronger encryption settings, or a new envelope version.
- The exception that is left when the computer cannot provide 64 MiB for the key derivation.
- New options or config keys. Package targets and PV selection stay as they are.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `github-auth`: a damaged envelope is reported before the password prompt when the damage is visible without the password, and the errors for an envelope that cannot be opened name the key and the repair.
- `test-coverage`: the required product surfaces include refusing a damaged envelope before the prompt.

## Impact

- **Envelope:** `src/Config/TokenEnvelope.hs`.
- **Decryption:** `src/Update/Auth.hs`. `outdated`, `update` and `rebuild` all decrypt through it.
- **Tests:** `test/Test/Assets.hs`, `test/Test/GitHubResilience.hs`.
- **Documentation:** the `github-token` section of `README.md`. `CONTRIBUTING.md` and `AGENTS.md` mention nothing that changes.
- Every envelope that the program has written still opens with its password. No new dependency.
