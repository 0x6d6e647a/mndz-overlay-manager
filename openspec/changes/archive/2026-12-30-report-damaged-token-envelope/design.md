# Design

## Context

See `proposal.md` for the motivation. This describes the code as of `13036aa`.

After `mndz1.`, an envelope is base64url without padding:

```
| iterations | memory KiB | lanes | salt | nonce | encrypted token | tag |
|     4      |     4      |   1   |  16  |  24   |   any length    | 16  |   bytes
|<- 12 characters, always AAAAAwABAAAB ->|
```

- `decryptConfigEnvelope` in `src/Update/Auth.hs` is the only caller that decrypts. It returns a cached token, else looks for a terminal, prompts, and only then calls `unwrapToken`, which decodes, derives the key and decrypts in one step.
- `hash` in crypton 1.0.6 calls `error` for every failure of its C library, a refused allocation included. The call is an `unsafe` foreign import, so Haskell code cannot stop it. In a test with 2^32 - 1 iterations, the first Ctrl-C had no effect for 2 seconds and the second ended the program.
- With the real settings, one key derivation took 0.14 seconds on this computer.
- `testEnvelopeParams` and `wrapTokenWith` are exported only for tests. `wrapToken` is the only function that writes envelopes, always with 3 iterations, 64 MiB and 1 lane.

## Goals / Non-Goals

**Goals:**

- No path from an unchecked number to the key derivation, enforced by the types.
- No new export that only tests use.

**Non-Goals:**

- Room for a second set of settings. Whoever raises the defaults adds the second set then, and keeps the first so that old envelopes still open.

## Decisions

### D1: Split decryption into a check and an opening step

`Config.TokenEnvelope` gets an abstract type `Envelope` with the salt, the nonce and the encrypted token with its tag. One function makes it from the text or returns the error, without a password. A second one opens it with a password. They replace `decodeEnvelope` and `unwrapToken`. The opening step always derives the key with `defaultEnvelopeParams`, because an `Envelope` with other settings cannot exist.

- *Only catch the exception:* does not stop the long runs or limit the memory.
- *A separate check function beside `unwrapToken`:* less change, but a later caller can forget it.

### D2: Accept exactly the settings that the program writes

The check compares the three numbers with `defaultEnvelopeParams`. This finds all 756 wrong characters in the first 12.

- *A range, such as 1 to 10 iterations and up to 1 GiB:* about 160 of the 756 get through and look like a wrong password.
- *The real settings and the test settings:* the program would accept settings that only tests use.

### D3: Check after the cached token and before the terminal

`decryptConfigEnvelope` returns a cached token first, then checks the envelope, then looks for a terminal, then prompts. A run without a terminal therefore reports the damage, which is what has to be repaired first. The check stays out of `Config.Loader`, so that commands that do not need the token still work.

### D4: Messages

| Case | Text |
|---|---|
| Before the prompt | `github-token in the config file is damaged (<reason>); run github-token --force to store a fine-grained PAT again` |
| After the password | `incorrect wrap password, or github-token in the config file is damaged; try again, or run github-token --force to store a fine-grained PAT again` |

The checks run in this order, and the first one that fails gives the reason:

1. A character outside the base64url alphabet: `it contains invalid characters`.
2. A length with remainder 1 when divided by 4, or fewer than 65 bytes, the empty envelope included: `it is cut off`. The decoder reports the first of these like an invalid character, so the characters have to be checked separately.
3. Other settings: `its encryption settings are not the ones that this program writes`. The numbers are not shown, because they are part of the envelope.

A value without the prefix `mndz1.` cannot get here, because loading the config refuses it. The function still returns an error for it, without the value.

### D5: Tests use the real settings

`testEnvelopeParams` and `wrapTokenWith` are removed, and the tests use `wrapToken`. The tests derive a key about 13 times, so this adds about 2 seconds of CPU time in total. Tests for damage change a real envelope and need no export for writing other settings.

## Risks / Trade-offs

- [A lost or added character in the middle can be reported as "cut off", as other settings, or only after the password] → The repair is the same in every case.
- [An older version of the program calls an envelope with later, stronger settings damaged] → Such settings do not exist. The change that adds them can also use a new prefix.
- [`github-token --force` asks for the PAT, which GitHub shows only once] → `README.md` says to create a new one when it is lost.
- [The key derivation can still end with the exception when 64 MiB cannot be allocated] → Accepted. The program needs far more memory than that for its other work.
