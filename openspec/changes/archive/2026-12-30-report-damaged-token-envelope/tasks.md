# Tasks

Never read, copy or decrypt the real token, and do not use the real config. Tests make their envelopes with `wrapToken` from a made-up token and password. Do not build or run tests while another session or an `update` is running.

## 1. Before the work

- [x] 1.1 Confirm that no other session and no `update` is building in `dist/`. Verify that `git status --short` shows nothing but this change's folder, and that `git diff 13036aa -- src app test` is empty. If something has changed, check the design against it first.

## 2. Check before the prompt

- [x] 2.1 Split decryption in `src/Config/TokenEnvelope.hs` into the check and the opening step (D1, D2) with the messages of D4. Remove `decodeEnvelope`, `unwrapToken`, `testEnvelopeParams` and `wrapTokenWith`, and use `wrapToken` in the tests (D5). Verify with tests in `test/Test/Assets.hs`:
  - an envelope from `wrapToken` starts with `mndz1.AAAAAwABAAAB`, opens with its password, and does so with spaces around it;
  - each of the 756 wrong characters in the first 12 is refused because of the settings, without a password;
  - an envelope cut to each length from 0 to 64 bytes, and one with an impossible number of characters, is refused because it is cut off;
  - `+`, `=`, a space inside and a non-ASCII character are refused as invalid characters;
  - a wrong password, a changed byte in the salt, nonce, encrypted token and tag, and a missing last byte give the message for the time after the password;
  - no message contains the envelope after `mndz1.`, any 8 characters in a row of it, the password or the token.
- [x] 2.2 Check the envelope in `decryptConfigEnvelope` before the terminal and the prompt (D3). Verify with tests, in which every function of the prompt fails the test when it is called:
  - a visibly damaged envelope gives its error through `decryptConfigEnvelope` and through `prepareGitHubToken`, also when no terminal is available;
  - a cached token is returned without a check;
  - `prepareGitHubToken` reports nothing for a damaged envelope when the run makes no `api.github.com` call;
  - with `GITHUB_TOKEN` set, a damaged envelope is not reported. This test changes the environment, so it belongs to `environmentTests`;
  - the test for damaged settings fails without the check.
- [x] 2.3 Verify with a test that `github-token --force` replaces a damaged envelope and that the new one opens. Extend the existing test "github-token replaced with force" if its old value already counts as damaged. Verify that the test "envelope loads" in `test/Test/Config.hs` passes unchanged.
- [x] 2.4 Add to the `github-token` section of `README.md`: which commands report a damaged envelope and when, that other commands still work, and that the repair is `github-token --force`, with a new PAT when the old one is lost. Verify the text against the delta of `github-auth` and the messages in the code.

## 3. Quality gate

- [x] 3.1 Run `openspec validate report-damaged-token-envelope` and `just check`. Verify that the change is valid, with no warning except for the length of the existing requirement in `test-coverage`. Verify that `just check` passes without a lowered coverage floor and without a new exception for stan, weeder, coverage or compiler warnings.

## Workflow follow-up

- Archive the change and merge its spec deltas.
