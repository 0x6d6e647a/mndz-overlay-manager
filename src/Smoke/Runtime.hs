{-# LANGUAGE OverloadedStrings #-}

-- | Resolve and verify in the same ephemeral Portage environment as emerge.
module Smoke.Runtime (resolveRuntime, verifyRuntime, initialTargets) where

import Control.Monad (unless, when)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT, throwE)
import Data.Char (isAlphaNum, isAscii, isDigit)
import Data.Containers.ListUtils (nubOrd)
import Data.Text (Text)
import Data.Text qualified as T
import Overlay.Types (ebuildAtom)
import Smoke.Plan (LaneRuntime (..), RuntimeCap (..), SmokeRun (..))
import Smoke.Tree (shellQuote)
import System.Exit (ExitCode (..))
import Update.Process (ProcessResult (..))
import Update.Runtime.Ceilings (KeywordTier (..))

type Probe = [String] -> IO ProcessResult

initialTargets :: SmokeRun -> [Text]
initialTargets run = [target | Just cap <- [srCap run], capTier cap == Tilde, capRuntime cap `notElem` [RuntimeRust, RuntimeBun], target <- capTargets cap]

-- Use the session's Portage for slot metadata and atom semantics (including
-- revisions, ~ pins and subslots). EROOT includes EPREFIX in a RAP prefix.
query :: String -> Text -> [String]
query code target = ["python3", "-c", unlines ["import portage, sys", "trees = portage.db[portage.settings['EROOT']]", "atom = portage.dep.Atom(sys.argv[1])", code], T.unpack target]

installed :: Text -> [String]
installed =
  query $
    unlines
      [ "db = trees['vartree'].dbapi",
        "print(' '.join(db.match(atom.cp)) or 'absent')",
        "sys.exit(0 if db.match(atom) else 3)"
      ]

slotStatus :: Text -> Text -> [String]
slotStatus arch =
  query $
    unlines
      [ "db = trees['porttree'].dbapi",
        "keywords = {k for cpv in db.xmatch('match-all', atom) for k in db.aux_get(cpv, ['KEYWORDS'])[0].split()}",
        "arch = " <> show (T.unpack arch),
        "print('stable' if arch in keywords else 'testing' if '~'+arch in keywords else 'missing')"
      ]

-- Only explicit incompatibility with the active ebuild dependencies may
-- eliminate a provider before the full --onlydeps plan. In particular, a
-- missing USE flag on rust-bin must not prompt a USE change.
providerCheck :: SmokeRun -> Text -> [String]
providerCheck run target = query code target <> ["=" <> T.unpack (ebuildAtom (srEbuild run)) <> "::mndz"]
  where
    code =
      unlines
        [ "db = trees['porttree'].dbapi",
          "pkg, = db.xmatch('match-all', portage.dep.Atom(sys.argv[2], allow_repo=True))",
          "settings = portage.config(clone=portage.settings)",
          "settings.setcpv(pkg, mydb=db)",
          "flags = settings['PORTAGE_USE'].split()",
          "fields = db.aux_get(pkg, ['BDEPEND','DEPEND','RDEPEND'])",
          "deps = portage.dep.use_reduce(' '.join(fields), uselist=flags, flat=True, token_class=portage.dep.Atom)",
          "rust = [d for d in deps if getattr(d,'cp',None) in ('dev-lang/rust','dev-lang/rust-bin') and not d.blocker]",
          "if not rust: sys.exit('no Rust dependency found')",
          "eligible = set(db.xmatch('match-all',atom))",
          "print('compatible' if any(eligible.intersection(db.xmatch('match-all',d)) for d in rust if d.cp == atom.cp) else 'incompatible')"
        ]

verifyRuntime :: Probe -> Text -> ExceptT Text IO ()
verifyRuntime probe target = do
  res <- lift (probe (installed target))
  let observed = T.strip (T.pack (prStdout res))
  case prExitCode res of
    ExitSuccess -> pure ()
    ExitFailure 3 -> throwE ("expected " <> target <> ", observed " <> observed)
    _ -> throwE ("installed query failed for " <> target)

resolveRuntime :: Probe -> [String] -> [String] -> SmokeRun -> ExceptT Text IO (Maybe Text)
resolveRuntime probe deps excludes run = case (srCap run, srPythonSlot run) of
  (Just cap, _) -> Just <$> choose cap (capTargets cap)
  (_, Just slot) -> do
    let target = "dev-lang/python:" <> slot
    status <- checked (slotStatus (srArch run) target)
    case T.strip (T.pack (prStdout status)) of
      "stable" -> pure ()
      "testing" -> discover target [target]
      _ -> throwE ("cannot establish availability of " <> target)
    pure (Just target)
  _ -> pure Nothing
  where
    checked args = do
      res <- lift (probe args)
      unless (prExitCode res == ExitSuccess) (throwE "runtime resolution failed")
      pure res
    -- Replace the entire provisional file, never append across providers.
    write atoms = do
      let body = T.unlines [a <> " ~" <> srArch run | a <- atoms]
      _ <- checked ["sh", "-c", "printf '%s' " <> shellQuote (T.unpack body) <> " > \"${EPREFIX}/etc/portage/package.accept_keywords/smoke-runtime\""]
      pure ()
    pretend = ["--pretend", "--color=n"]
    discover target initial = do
      unless (null initial) (write initial)
      let args flags = ["emerge"] <> pretend <> ["--oneshot", "--usepkg"] <> excludes <> flags <> [T.unpack target]
      proposal <- lift (probe (args ["--autounmask=y", "--autounmask-write=n", "--autounmask-keep-masks=y", "--autounmask-use=n", "--autounmask-license=n", "--autounmask-unrestricted-atoms=n"]))
      case keywords (srArch run) proposal of
        Nothing -> throwE ("unrecognized resolution for " <> target)
        Just changes -> do
          unless (null changes) $ do
            -- Validate the entire batch with Portage's own CPV grammar before writing.
            _ <- checked (["python3", "-c", "import portage,sys; [portage.dep.Atom(a) for a in sys.argv[1:]]"] <> map T.unpack changes)
            write (initial <> changes)
          _ <- checked (args ["--autounmask=n"])
          pure ()
    choose _ [] = throwE "no eligible runtime provider"
    choose cap (target : rest) = do
      let rust = capRuntime cap == RuntimeRust
      compatible <-
        if rust
          then do
            status <- checked (providerCheck run target)
            case T.strip (T.pack (prStdout status)) of
              "compatible" -> pure True
              "incompatible" -> pure False
              _ -> throwE ("unknown provider constraints for " <> target)
          else pure True
      if not compatible
        then choose cap rest
        else do
          when (capTier cap == Tilde) (discover target [target | rust])
          if not rust
            then pure target
            else do
              plan <- checked (deps <> pretend <> ["--autounmask=n", "--verbose"])
              case rustPlan plan of
                [cpv] | matches target cpv -> pure target
                [cpv] | any (`matches` cpv) rest -> do
                  when (capTier cap == Tilde) (write [])
                  choose cap rest
                [] -> verifyRuntime probe target >> pure target
                _ -> throwE ("ambiguous dependency plan for " <> target)

-- Binary plans may append a numeric build id after the PVR.
matches :: Text -> Text -> Bool
matches target cpv = cpv == expected || maybe False (\s -> not (T.null s) && T.all isDigit s) (T.stripPrefix (expected <> "-") cpv)
  where
    expected = T.drop 1 target

rustPlan :: ProcessResult -> [Text]
rustPlan res =
  nubOrd
    [ cpv
    | line <- T.lines (T.pack (prStdout res)),
      any (`T.isPrefixOf` line) ["[ebuild", "[binary"],
      name : _ <- [T.words (T.drop 1 (snd (T.breakOn "]" line)))],
      let cpv = T.takeWhile (/= ':') name,
      "dev-lang/rust-" `T.isPrefixOf` cpv
    ]

keywords :: Text -> ProcessResult -> Maybe [Text]
keywords arch res
  | any suspicious output = Nothing
  | otherwise = case break (== header) output of
      (_, []) | prExitCode res == ExitSuccess -> Just []
      (_, _ : body) | prExitCode res `elem` [ExitSuccess, ExitFailure 1] -> do
        atoms <- traverse parse (filter (not . note) body)
        if null atoms then Nothing else Just (nubOrd atoms)
      _ -> Nothing
  where
    output = map T.strip (T.lines (T.pack (prStdout res <> "\n" <> prStderr res)))
    header = "The following keyword changes are necessary to proceed:"
    suspicious line = ("=" `T.isPrefixOf` line && header `notElem` output) || "!!!" `T.isPrefixOf` line || (line /= header && "changes are necessary" `T.isInfixOf` line)
    note line =
      T.null line
        || "#" `T.isPrefixOf` line
        || line == "(see \"package.accept_keywords\" in the portage(5) man page for more details)"
        || line `elem` ["* In order to avoid wasting time, backtracking has terminated early", "* due to the above autounmask change(s). The --autounmask-backtrack=y", "* option can be used to force further backtracking, but there is no", "* guarantee that it will produce a solution."]
    parse line = case T.words line of
      [atom, kw]
        | kw == "~" <> arch,
          Just cpv <- T.stripPrefix "=" atom,
          [cat, pv] <- T.splitOn "/" cpv,
          all valid [cat, pv],
          any version (drop 1 (T.splitOn "-" pv)) ->
            Just atom
      _ -> Nothing
    valid s = not (T.null s) && T.all (\c -> isAscii c && (isAlphaNum c || c `elem` ("_+.-" :: String))) s
    version s = case T.uncons s of
      Just (c, _) -> isDigit c
      _ -> False
