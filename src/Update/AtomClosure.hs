{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}
{-# LANGUAGE TupleSections #-}

-- | Overlay-internal DEPEND-family parse, PV satisfiability, reverse-dep
-- keep, and overlay-write wait/refuse (not Graph 1 wait-edges).
module Update.AtomClosure
  ( OverlayAtom (..),
    VersionOp (..),
    DepNeed (..),
    ProviderVer (..),
    GitMvRenamePlan (..),
    asSlotZero,
    AtomClosureSession (..),
    AtomClosureTerminal (..),
    parseConsumerNeeds,
    validateCandidateClosure,
    ObservableSet (..),
    observableSet,
    observablePath,
    firstObservableChange,
    committedKeepPVs,
    committedRenamePlan,
    prettyOverlayAtom,
    atomMatchesPV,
    pvsSatisfyNeed,
    keepProviderPVs,
    extrasBeyondKeep,
    keepPVsForProvider,
    renameAwayUnsatisfied,
    waitCycleWithEdge,
    prettyWaitCycle,
    atomClosureRefuseMessage,
    atomClosureProviderFailedMessage,
    atomClosureParseMessage,
    atomClosureSlotMessage,
    atomClosureBlockerMessage,
    atomClosureUnknownOpMessage,
    atomClosureWaitReason,
    listOverlayPackageKeys,
    listNonLiveProviderPVs,
    remainingConsumerBodies,
    mkAtomClosureSession,
    plannedRemainingFromWork,
    wireAtomClosureSlots,
    wireAtomClosureDiskWait,
    recordAtomClosureTerminal,
    AtomClosureObserve (..),
    observeAtomClosure,
    observeCommittedAtomClosure,
    awaitAtomProvider,
    guardGitMvRenameAway,
  )
where

import CLI.Progress (MultiHandle (..), mhWait)
import Control.Concurrent.MVar
  ( MVar,
    modifyMVar,
    newEmptyMVar,
    newMVar,
    putMVar,
    readMVar,
    tryPutMVar,
    tryReadMVar,
  )
import Control.Exception (bracket_)
import Control.Monad (foldM, join, unless, void)
import Control.Monad.Trans.Except (ExceptT (..), runExceptT, throwE)
import Data.Char (isAlphaNum)
import Data.Containers.ListUtils (nubOrd)
import Data.Foldable (find, for_)
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, fromMaybe, maybeToList)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Overlay.Discovery (parseEbuildFileName)
import Overlay.Version
  ( EbuildVersion (..),
    comparePV,
    parseEbuildVersion,
    renderPV,
    samePV,
  )
import System.Directory (doesDirectoryExist)
import System.Exit (ExitCode (..))
import System.FilePath (splitDirectories, (</>))
import System.IO.Error (tryIOError)
import Update.EbuildEdit (parseEbuildSlot)
import Update.Git (OverlayCandidate (..), gitRevParseHead)
import Update.Go.Plan (isLivePackageVersion)
import Update.OverlayTree
  ( InTree,
    listEbuildNames,
    readEbuildEither,
    tryEbuild,
  )
import Update.Process (CommandRunner, Measure (..), ProcessMode (..), ProcessRequest (..), ProcessResult (..))
import Update.Types
  ( PackageKey (..),
    mkPackageKey,
    packageKeyText,
    splitPackageKey,
  )

------------------------------------------------------------------------
-- Public types
------------------------------------------------------------------------

data VersionOp
  = OpUnversioned
  | OpGe
  | OpLe
  | OpGt
  | OpLt
  | OpEq
  | OpApprox
  deriving (Eq, Show)

data OverlayAtom = OverlayAtom
  { oaKey :: PackageKey,
    oaOp :: VersionOp,
    oaVersion :: Maybe EbuildVersion
  }
  deriving (Eq, Show)

-- | Retained provider ebuild PV plus whether @SLOT@ is @0@ (or omitted).
data ProviderVer = ProviderVer
  { pvVersion :: EbuildVersion,
    pvSlotZero :: Bool
  }
  deriving (Eq, Show)

-- | GitMv mutation after the rename-away guard.
data GitMvRenamePlan
  = GitMvRenameNewest
  | GitMvAddKeepPin
  deriving (Eq, Show)

asSlotZero :: [EbuildVersion] -> [ProviderVer]
asSlotZero = map (`ProviderVer` True)

bunBinKey :: PackageKey
bunBinKey = mkPackageKey "dev-lang" "bun-bin"

-- | Required overlay-internal constraint after USE over-approx and
-- non-overlay @||@ filtering.
data DepNeed
  = NeedAtom OverlayAtom
  | -- | At least one overlay-named alternative.
    NeedOr [OverlayAtom]
  deriving (Eq, Show)

data AtomClosureTerminal
  = TerminalOverlayOk
  | TerminalOverlayFail
  | TerminalOverlayCycle Text
  deriving (Eq, Show)

data AtomClosureSession = AtomClosureSession
  { -- | Selected packages' planned remaining non-live PVs.
    acsPlannedRemaining :: Map PackageKey [EbuildVersion],
    acsGates :: Map PackageKey (MVar AtomClosureTerminal),
    acsWaiting :: MVar (Map PackageKey PackageKey),
    acsSlotRelease :: IORef (IO ()),
    acsSlotAcquire :: IORef (IO ()),
    acsDiskWait :: IORef (PackageKey -> Set PackageKey -> IO ())
  }

------------------------------------------------------------------------
-- Operator-facing messages
------------------------------------------------------------------------

prettyOverlayAtom :: OverlayAtom -> Text
prettyOverlayAtom atom =
  opPrefix (oaOp atom)
    <> packageKeyText (oaKey atom)
    <> maybe "" (\v -> "-" <> renderPV v) (oaVersion atom)
  where
    opPrefix = \case
      OpUnversioned -> ""
      OpGe -> ">="
      OpLe -> "<="
      OpGt -> ">"
      OpLt -> "<"
      OpEq -> "="
      OpApprox -> "~"

atomClosureRefuseMessage :: PackageKey -> OverlayAtom -> Text
atomClosureRefuseMessage consumer atom =
  packageKeyText consumer
    <> ": overlay-internal atom "
    <> prettyOverlayAtom atom
    <> " is unsatisfied by remaining "
    <> packageKeyText (oaKey atom)
    <> " ebuilds; update "
    <> packageKeyText (oaKey atom)
    <> " or run untargeted `update`"

atomClosureProviderFailedMessage :: PackageKey -> PackageKey -> Text
atomClosureProviderFailedMessage consumer provider =
  packageKeyText consumer
    <> ": overlay-internal atom provider "
    <> packageKeyText provider
    <> " hard-failed; not overlay-mutating"

atomClosureParseMessage :: PackageKey -> Text -> Text
atomClosureParseMessage consumer reason =
  packageKeyText consumer
    <> ": could not parse overlay-internal DEPEND-family atoms: "
    <> reason

atomClosureSlotMessage :: PackageKey -> Text -> Text
atomClosureSlotMessage consumer atomText =
  packageKeyText consumer
    <> ": overlay-internal atom "
    <> atomText
    <> " has an explicit slot other than 0"

atomClosureBlockerMessage :: PackageKey -> Text -> Text
atomClosureBlockerMessage consumer atomText =
  packageKeyText consumer
    <> ": overlay-internal blocker "
    <> atomText
    <> " is not supported"

atomClosureUnknownOpMessage :: PackageKey -> Text -> Text
atomClosureUnknownOpMessage consumer tok =
  packageKeyText consumer
    <> ": overlay-internal atom "
    <> tok
    <> " has an unknown version operator"

atomClosureWaitReason :: PackageKey -> Text
atomClosureWaitReason provider = "waiting on " <> packageKeyText provider

prettyWaitCycle :: [PackageKey] -> Text
prettyWaitCycle keys =
  "overlay-internal atom-closure wait cycle: "
    <> T.intercalate " -> " (map packageKeyText keys)

------------------------------------------------------------------------
-- PV match / keep / rename-away (pure)
------------------------------------------------------------------------

atomMatchesPV :: OverlayAtom -> EbuildVersion -> Bool
atomMatchesPV atom pv =
  case (oaOp atom, oaVersion atom) of
    (OpUnversioned, _) -> True
    (_, Nothing) -> False
    (OpGe, Just want) -> cmp (Just GT) (Just EQ)
      where
        cmp a b = comparePV pv want `elem` [a, b]
    (OpLe, Just want) -> comparePV pv want `elem` [Just LT, Just EQ]
    (OpGt, Just want) -> comparePV pv want == Just GT
    (OpLt, Just want) -> comparePV pv want == Just LT
    (OpEq, Just want) ->
      samePV pv want && (oaKey atom /= bunBinKey || revision pv == revision want)
    (OpApprox, Just want) -> samePV pv want
  where
    revision (Numeric _ rev) = fromMaybe 0 rev
    revision (Raw _) = 0

-- | bun-bin floor / omitted-slot atoms match SLOT=0 only; compile-pin
-- @=@ / @~@ matches that PV any SLOT (including @SLOT="${PV}"@ pins).
atomMatchesProvider :: OverlayAtom -> ProviderVer -> Bool
atomMatchesProvider atom pv =
  atomMatchesPV atom (pvVersion pv) && bunSlotOk
  where
    bunSlotOk
      | oaKey atom /= bunBinKey = True
      | oaOp atom == OpEq || oaOp atom == OpApprox = True
      | otherwise = pvSlotZero pv

pvsSatisfyNeed :: (PackageKey -> [ProviderVer]) -> DepNeed -> Bool
pvsSatisfyNeed pvsOf = \case
  NeedAtom atom -> any (atomMatchesProvider atom) (pvsOf (oaKey atom))
  NeedOr atoms ->
    any (\atom -> any (atomMatchesProvider atom) (pvsOf (oaKey atom))) atoms

-- | Planned unique PVs that exist on disk, plus extras still required by
-- remaining consumer needs. Never invents a PV that is not on disk.
keepProviderPVs ::
  PackageKey ->
  [EbuildVersion] ->
  [ProviderVer] ->
  (PackageKey -> [ProviderVer]) ->
  [DepNeed] ->
  [EbuildVersion]
keepProviderPVs provider unique disk pvsOf needs =
  map pvVersion (foldl' removeIfSafe disk extras)
  where
    extras = filter (not . planned) disk
    planned p = any (samePV (pvVersion p)) unique
    pvsWith current k
      | k == provider = current
      | otherwise = pvsOf k
    relevant = filter (\need -> needMentions provider need && pvsSatisfyNeed (pvsWith disk) need) needs
    removeIfSafe kept extra =
      let remaining = filter (/= extra) kept
       in if all (pvsSatisfyNeed (pvsWith remaining)) relevant then remaining else kept

needMentions :: PackageKey -> DepNeed -> Bool
needMentions k = \case
  NeedAtom atom -> oaKey atom == k
  NeedOr atoms -> any (\a -> oaKey a == k) atoms

extrasBeyondKeep :: [EbuildVersion] -> [EbuildVersion] -> [EbuildVersion]
extrasBeyondKeep disk keep =
  [p | p <- disk, not (any (samePV p) keep)]

-- | Remaining provider PVs after renaming Old to New (New included; Old dropped
-- unless it is the same PV as New).
remainingAfterRename ::
  [ProviderVer] ->
  EbuildVersion ->
  EbuildVersion ->
  [ProviderVer]
remainingAfterRename disk old new =
  ProviderVer new True
    : [p | p <- disk, not (samePV (pvVersion p) old)]

-- | 'Just' the first remaining consumer need that remaining provider PVs
-- would not satisfy.
renameAwayUnsatisfied ::
  PackageKey ->
  [ProviderVer] ->
  EbuildVersion ->
  EbuildVersion ->
  (PackageKey -> [ProviderVer]) ->
  [DepNeed] ->
  Maybe OverlayAtom
renameAwayUnsatisfied provider disk old new pvsOf needs =
  let remaining = remainingAfterRename disk old new
      pvs k
        | k == provider = remaining
        | otherwise = pvsOf k
      relevant = filter (needMentions provider) needs
   in firstUnsatisfiedAtom pvs relevant

isExactBunBinPin :: PackageKey -> EbuildVersion -> OverlayAtom -> Bool
isExactBunBinPin provider old atom =
  provider == bunBinKey
    && oaKey atom == bunBinKey
    && (oaOp atom == OpEq || oaOp atom == OpApprox)
    && maybe False (samePV old) (oaVersion atom)

firstUnsatisfiedAtom :: (PackageKey -> [ProviderVer]) -> [DepNeed] -> Maybe OverlayAtom
firstUnsatisfiedAtom pvsOf = go
  where
    go [] = Nothing
    go (NeedAtom atom : rest)
      | pvsSatisfyNeed pvsOf (NeedAtom atom) = go rest
      | otherwise = Just atom
    go (NeedOr atoms : rest)
      | pvsSatisfyNeed pvsOf (NeedOr atoms) = go rest
      | otherwise =
          case atoms of
            (a : _) -> Just a
            [] -> go rest

-- | If adding consumer→provider creates a cycle, return the cycle path
-- starting at consumer.
waitCycleWithEdge ::
  Map PackageKey PackageKey ->
  PackageKey ->
  PackageKey ->
  Maybe [PackageKey]
waitCycleWithEdge waiting consumer provider
  | consumer == provider = Just [consumer]
  | otherwise =
      case pathTo consumer provider waiting of
        Just back -> Just (consumer : back)
        Nothing -> Nothing

pathTo :: PackageKey -> PackageKey -> Map PackageKey PackageKey -> Maybe [PackageKey]
pathTo target from waiting = go Set.empty from
  where
    go seen cur
      | cur == target = Just [cur]
      | cur `Set.member` seen = Nothing
      | otherwise =
          case Map.lookup cur waiting of
            Nothing -> Nothing
            Just nxt -> (cur :) <$> go (Set.insert cur seen) nxt

------------------------------------------------------------------------
-- DEPEND-family parse
------------------------------------------------------------------------

dependVars :: [Text]
dependVars = ["DEPEND", "RDEPEND", "BDEPEND", "PDEPEND", "IDEPEND"]

parseConsumerNeeds ::
  Set PackageKey ->
  PackageKey ->
  Text ->
  Either Text [DepNeed]
parseConsumerNeeds overlayKeys consumer body =
  case expandDependFamily body of
    Left err -> Left (atomClosureParseMessage consumer err)
    Right expanded -> parseDepString overlayKeys consumer expanded

expandDependFamily :: Text -> Either Text Text
expandDependFamily body = do
  assigns <- extractDependAssignments body
  let env0 = Map.fromList [(v, "") | v <- dependVars]
  env <- foldM applyAssign env0 assigns
  let parts = [Map.findWithDefault "" v env | v <- dependVars]
  pure (T.unwords (filter (not . T.null) parts))

data AssignOp = AssignSet | AssignAppend
  deriving (Eq)

applyAssign :: Map Text Text -> (Text, AssignOp, Text) -> Either Text (Map Text Text)
applyAssign env (var, op, raw) =
  let expanded = expandVars env raw
   in Right $
        case op of
          AssignSet -> Map.insert var expanded env
          AssignAppend ->
            Map.insert
              var
              (T.unwords (filter (not . T.null) [Map.findWithDefault "" var env, expanded]))
              env

expandVars :: Map Text Text -> Text -> Text
expandVars env t =
  foldl'
    (\acc v -> T.replace ("${" <> v <> "}") (Map.findWithDefault "" v env) acc)
    t
    dependVars

-- | DEPEND-family assignments in file order, including @+=@.
extractDependAssignments :: Text -> Either Text [(Text, AssignOp, Text)]
extractDependAssignments body = go True [] (T.unpack body)
  where
    go _ acc [] = Right (reverse acc)
    go lined acc xs@(c : cs)
      | lined,
        Just (var, rest) <- matchVar (dropWhile isHoriz xs),
        Just (op, afterEq) <- matchEq rest =
          case takeAssignValue afterEq of
            Left err -> Left err
            Right (val, rest') ->
              -- Remainder starts after the value; not a line start until a newline.
              go False ((var, op, val) : acc) rest'
      | otherwise = go (c == '\n') acc cs
    isHoriz ch = ch == ' ' || ch == '\t'

matchVar :: String -> Maybe (Text, String)
matchVar s = go dependVars
  where
    go [] = Nothing
    go (v : vs) =
      let u = T.unpack v
       in if u `isPrefixOf` s
            then Just (v, drop (length u) s)
            else go vs

matchEq :: String -> Maybe (AssignOp, String)
matchEq s =
  let s' = dropWhile (\c -> c == ' ' || c == '\t') s
   in case s' of
        '+' : '=' : rest -> Just (AssignAppend, rest)
        '=' : rest -> Just (AssignSet, rest)
        _ -> Nothing

isPrefixOf :: String -> String -> Bool
isPrefixOf pref xs = take (length pref) xs == pref

takeAssignValue :: String -> Either Text (Text, String)
takeAssignValue s =
  let s' = dropWhile (\c -> c == ' ' || c == '\t') s
   in case s' of
        '"' : rest ->
          case spanUnescaped '"' rest of
            Nothing -> Left "unparseable DEPEND-family assignment (unterminated \")"
            Just (val, after) -> Right (T.pack val, after)
        '\'' : rest ->
          case spanUnescaped '\'' rest of
            Nothing -> Left "unparseable DEPEND-family assignment (unterminated ')"
            Just (val, after) -> Right (T.pack val, after)
        _ ->
          let (tok, rest) = span (\c -> c /= ' ' && c /= '\t' && c /= '\n' && c /= '#') s'
           in Right (T.pack tok, rest)

spanUnescaped :: Char -> String -> Maybe (String, String)
spanUnescaped q = go []
  where
    go _ [] = Nothing
    go acc (x : xs)
      | x == '\\',
        y : ys <- xs =
          go (acc ++ [y]) ys
      | x == q = Just (acc, xs)
      | otherwise = go (acc ++ [x]) xs

------------------------------------------------------------------------
-- Dep string tokenizer / parser
------------------------------------------------------------------------

data Tok
  = TokWord Text
  | TokUse Text
  | TokOr
  | TokLParen
  | TokRParen
  deriving (Eq, Show)

tokenizeDep :: Text -> [Tok]
tokenizeDep = go . T.unpack
  where
    go [] = []
    go (c : cs)
      | c == '#' = go (dropWhile (/= '\n') cs)
      | c == ' ' || c == '\t' || c == '\n' || c == '\r' = go cs
      | c == '(' = TokLParen : go cs
      | c == ')' = TokRParen : go cs
      | c == '|', '|' : rest <- cs = TokOr : go rest
      | otherwise =
          let (w, rest) = span atomChar (c : cs)
           in if null w
                then go cs
                else case rest of
                  '?' : rest' -> TokUse (T.pack w) : go rest'
                  _ -> TokWord (T.pack w) : go rest
    atomChar ch =
      isAlphaNum ch
        || ch `elem` ("_+-./:~!<>=*[]" :: String)

parseDepString ::
  Set PackageKey ->
  PackageKey ->
  Text ->
  Either Text [DepNeed]
parseDepString overlayKeys consumer txt = do
  let toks = tokenizeDep txt
  (items, rest) <- parseSeq overlayKeys consumer toks
  unless (null rest) $
    Left "unparseable DEPEND-family (unbalanced group)"
  pure (concat items)

-- | Sequence of items until RParen or end. Each item yields zero or more needs.
parseSeq ::
  Set PackageKey ->
  PackageKey ->
  [Tok] ->
  Either Text ([[DepNeed]], [Tok])
parseSeq overlayKeys consumer = go []
  where
    go acc [] = Right (reverse acc, [])
    go acc (TokRParen : rest) = Right (reverse acc, TokRParen : rest)
    go acc toks = do
      (item, rest) <- parseItem overlayKeys consumer toks
      go (item : acc) rest

parseItem ::
  Set PackageKey ->
  PackageKey ->
  [Tok] ->
  Either Text ([DepNeed], [Tok])
parseItem overlayKeys consumer = \case
  [] -> Left "unparseable DEPEND-family (unexpected end)"
  (TokOr : TokLParen : rest) -> do
    (inner, rest') <- parseSeq overlayKeys consumer rest
    case rest' of
      (TokRParen : more) -> do
        let atoms = concatMap needAtoms (concat inner)
        if null atoms
          then Right ([], more)
          else Right ([NeedOr atoms], more)
      _ -> Left "unparseable DEPEND-family (unterminated || group)"
  (TokUse _ : TokLParen : rest) -> do
    -- USE over-approx: still required.
    (inner, rest') <- parseSeq overlayKeys consumer rest
    case rest' of
      (TokRParen : more) -> Right (concat inner, more)
      _ -> Left "unparseable DEPEND-family (unterminated USE group)"
  (TokUse _ : rest) ->
    -- Flag token without a group; ignore.
    Right ([], rest)
  (TokLParen : rest) -> do
    (inner, rest') <- parseSeq overlayKeys consumer rest
    case rest' of
      (TokRParen : more) -> Right (concat inner, more)
      _ -> Left "unparseable DEPEND-family (unterminated group)"
  (TokRParen : _) -> Left "unparseable DEPEND-family (unexpected )"
  (TokWord w : rest) -> do
    mNeed <- classifyWord overlayKeys consumer w
    Right (maybeToList mNeed, rest)
  (TokOr : _) -> Left "unparseable DEPEND-family (|| without group)"

needAtoms :: DepNeed -> [OverlayAtom]
needAtoms = \case
  NeedAtom a -> [a]
  NeedOr as -> as

classifyWord ::
  Set PackageKey ->
  PackageKey ->
  Text ->
  Either Text (Maybe DepNeed)
classifyWord overlayKeys consumer w
  | T.null w = Right Nothing
  | otherwise =
      case parseAtomToken w of
        Left (AtomFailBlocker txt) ->
          case atomKeyFromFail txt of
            Just k
              | k `Set.member` overlayKeys && k /= consumer ->
                  Left (atomClosureBlockerMessage consumer txt)
            _ -> Right Nothing
        Left (AtomFailSlot txt) ->
          case atomKeyFromFail txt of
            Just k
              | k `Set.member` overlayKeys && k /= consumer ->
                  Left (atomClosureSlotMessage consumer txt)
            _ -> Right Nothing
        Left (AtomFailUnknownOp txt) ->
          case atomKeyFromFail txt of
            Just k
              | k `Set.member` overlayKeys && k /= consumer ->
                  Left (atomClosureUnknownOpMessage consumer txt)
            _ -> Right Nothing
        Left (AtomFailUnparseable txt) ->
          case atomKeyFromFail txt of
            Just k
              | k `Set.member` overlayKeys && k /= consumer ->
                  Left
                    ( atomClosureParseMessage
                        consumer
                        ("could not parse atom " <> txt)
                    )
            _ -> Right Nothing
        Right atom
          | oaKey atom == consumer -> Right Nothing
          | oaKey atom `Set.member` overlayKeys ->
              Right (Just (NeedAtom atom))
          | otherwise -> Right Nothing

data AtomFail
  = AtomFailBlocker Text
  | AtomFailSlot Text
  | AtomFailUnknownOp Text
  | AtomFailUnparseable Text

-- | Best-effort cat/pkg from a failed token (strip ops/blockers/slot).
atomKeyFromFail :: Text -> Maybe PackageKey
atomKeyFromFail tok =
  let t0 = T.dropWhile (== '!') tok
      t1 = dropOpPrefix t0
      noUse = T.takeWhile (/= '[') t1
      noSlot = T.takeWhile (/= ':') noUse
   in parseCatPkgKey noSlot

dropOpPrefix :: Text -> Text
dropOpPrefix t
  | ">=" `T.isPrefixOf` t = T.drop 2 t
  | "<=" `T.isPrefixOf` t = T.drop 2 t
  | "=" `T.isPrefixOf` t = T.drop 1 t
  | ">" `T.isPrefixOf` t = T.drop 1 t
  | "<" `T.isPrefixOf` t = T.drop 1 t
  | "~" `T.isPrefixOf` t = T.drop 1 t
  | "*" `T.isPrefixOf` t = T.drop 1 t
  | otherwise = t

parseCatPkgKey :: Text -> Maybe PackageKey
parseCatPkgKey t =
  case T.breakOn "/" t of
    (cat, rest)
      | not (T.null cat),
        Just ('/', pkgVer) <- T.uncons rest,
        not (T.null pkgVer) ->
          let pkg = stripVersionSuffix pkgVer
           in if T.null pkg then Nothing else Just (mkPackageKey cat pkg)
    _ -> Nothing

stripVersionSuffix :: Text -> Text
stripVersionSuffix pkgVer =
  case parseEbuildFileName (T.unpack (pkgVer <> ".ebuild")) of
    Just (pkg, _) -> T.pack pkg
    Nothing -> pkgVer

parseAtomToken :: Text -> Either AtomFail OverlayAtom
parseAtomToken raw0
  | T.null raw0 = Left (AtomFailUnparseable raw0)
  | otherwise =
      let (bang, afterBang) = T.span (== '!') raw0
          noUse = T.takeWhile (/= '[') afterBang
       in if T.length bang >= 1
            then Left (AtomFailBlocker raw0)
            else parseOpAtom noUse raw0

parseOpAtom :: Text -> Text -> Either AtomFail OverlayAtom
parseOpAtom tok raw =
  case splitOp tok of
    Left err -> Left err
    Right (op, rest) ->
      case splitSlot rest of
        Left err -> Left err
        Right restNoSlot ->
          case splitCatPkgVer restNoSlot of
            Nothing -> Left (AtomFailUnparseable raw)
            Just (key, mVer) ->
              case (op, mVer) of
                (OpUnversioned, Nothing) ->
                  Right OverlayAtom {oaKey = key, oaOp = op, oaVersion = Nothing}
                (OpUnversioned, Just v) ->
                  -- Bare cat/pkg-ver without operator is still an unversioned
                  -- name with a version suffix in the token; treat as exact PV
                  -- (Portage simple atom). Overlay-internal simple atoms in
                  -- mndz-overlay are unversioned cat/pkg *or* operator+ver.
                  -- A versioned atom without operator is valid Portage
                  -- (equals implied). Map to OpEq.
                  Right OverlayAtom {oaKey = key, oaOp = OpEq, oaVersion = Just v}
                (_, Nothing) -> Left (AtomFailUnknownOp raw)
                (_, Just v) ->
                  Right OverlayAtom {oaKey = key, oaOp = op, oaVersion = Just v}

splitOp :: Text -> Either AtomFail (VersionOp, Text)
splitOp t
  | ">=" `T.isPrefixOf` t = Right (OpGe, T.drop 2 t)
  | "<=" `T.isPrefixOf` t = Right (OpLe, T.drop 2 t)
  | "=" `T.isPrefixOf` t = Right (OpEq, T.drop 1 t)
  | ">" `T.isPrefixOf` t = Right (OpGt, T.drop 1 t)
  | "<" `T.isPrefixOf` t = Right (OpLt, T.drop 1 t)
  | "~" `T.isPrefixOf` t = Right (OpApprox, T.drop 1 t)
  | "*" `T.isPrefixOf` t = Left (AtomFailUnknownOp t)
  | otherwise = Right (OpUnversioned, t)

-- | Strip @:=@ / omitted-or-0 slots; fail on explicit non-0 slot.
splitSlot :: Text -> Either AtomFail Text
splitSlot t =
  case T.breakOn ":" t of
    (_, rest)
      | T.null rest -> Right t
      | otherwise ->
          let slotPart = T.drop 1 rest
              pkg = fst (T.breakOn ":" t)
           in if slotIsOmittedOrZero slotPart
                then Right pkg
                else Left (AtomFailSlot t)

slotIsOmittedOrZero :: Text -> Bool
slotIsOmittedOrZero s =
  let noEq = T.dropWhileEnd (== '=') s
      noSub = fst (T.breakOn "/" noEq)
   in T.null noEq || noSub == "0"

splitCatPkgVer :: Text -> Maybe (PackageKey, Maybe EbuildVersion)
splitCatPkgVer t =
  case T.breakOn "/" t of
    (cat, rest)
      | not (T.null cat),
        Just ('/', pkgVer) <- T.uncons rest,
        not (T.null pkgVer),
        validCatPkg cat pkgVer ->
          case parseEbuildFileName (T.unpack (pkgVer <> ".ebuild")) of
            Just (pkg, verStr) ->
              Just (mkPackageKey cat (T.pack pkg), Just (parseEbuildVersion (T.pack verStr)))
            Nothing ->
              Just (mkPackageKey cat pkgVer, Nothing)
    _ -> Nothing

validCatPkg :: Text -> Text -> Bool
validCatPkg cat pkgVer =
  T.all validCatChar cat
    && not (T.null pkgVer)
    && T.all validPkgChar pkgVer
  where
    validCatChar c = isAlphaNum c || c == '-' || c == '+' || c == '_'
    validPkgChar c = isAlphaNum c || c == '-' || c == '+' || c == '_' || c == '.'

------------------------------------------------------------------------
-- Overlay tree IO
------------------------------------------------------------------------

-- | Read dependency inputs directly from Git objects. Keep live entries in
-- the package inventory even though they cannot consume or provide atoms.
readCommittedEbuilds :: CommandRunner -> FilePath -> Text -> IO (Either Text [(PackageKey, FilePath, EbuildVersion, IO (Either Text Text))])
readCommittedEbuilds run root ref = do
  listing <- git ["ls-tree", "-r", "-z", T.unpack ref]
  pure $ do
    records <- T.splitOn "\0" <$> listing
    pure
      [ ( mkPackageKey (T.pack cat) (T.pack pn),
          path,
          parseEbuildVersion (T.pack version),
          if mode `elem` ["100644", "100755"] && kind == "blob"
            then git ["cat-file", "blob", T.unpack oid]
            else pure (Left "expected a regular ebuild file")
        )
      | record <- records,
        let (fields, suffix) = T.breakOn "\t" record
            path = T.unpack (T.drop 1 suffix),
        [mode, kind, oid] <- [T.words fields],
        [cat, pn, name] <- [splitDirectories path],
        not (skipRootEntry cat),
        Just (pkg, version) <- [parseEbuildFileName name],
        pkg == pn
      ]
  where
    git args = do
      result <- tryIOError (run (ProcessRequest (ExecCmd "git" (["-C", root] <> args)) Nothing Nothing "" Timed))
      pure $ case result of
        Left err -> Left (T.pack (show err))
        Right response -> case prExitCode response of
          ExitSuccess -> Right (T.pack (prStdout response))
          _ -> Left (T.strip (T.pack (prStderr response)))

-- | The candidate is the authority. Parent violations are used only to
-- classify findings, so a repair may remove even a historical parse error.
validateCandidateClosure :: CommandRunner -> FilePath -> OverlayCandidate -> IO (Either Text ())
validateCandidateClosure run root candidate = do
  parent <- readCommittedEbuilds run root (ocParent candidate)
  next <- readCommittedEbuilds run root (ocTree candidate)
  case (parent, next) of
    (Right before, Right after) -> do
      let keySet entries = Set.fromList [key | (key, _, _, _) <- entries]
          check entries = do
            bodies <- traverse readEntry [entry | entry@(_, _, version, _) <- entries, not (isLivePackageVersion version)]
            let providers =
                  Map.fromListWith
                    (<>)
                    [(key, [ProviderVer version (parseEbuildSlot body == "0")]) | ((key, _, version), Right body) <- bodies]
                pvs key = Map.findWithDefault [] key providers
                keys = keySet before <> keySet entries
                findings ((key, path, _), body) =
                  case body >>= parseConsumerNeeds keys key of
                    Left err -> [(path, "could not read or parse ebuild: " <> err)]
                    Right needs ->
                      [ (path, "unsatisfied overlay dependency " <> T.intercalate " or " (map prettyOverlayAtom (needAtoms need)))
                      | need <- needs,
                        not (pvsSatisfyNeed pvs need)
                      ]
            pure (concatMap findings bodies)
      violations <- check after
      case violations of
        [] -> pure (Right ())
        _ -> do
          inherited <- Set.fromList <$> check before
          pure . Left . T.intercalate "\n" $
            [ T.pack path <> ": " <> err <> if violation `Set.member` inherited then " (already present in HEAD)" else " (introduced by candidate)"
            | violation@(path, err) <- violations
            ]
    (Left err, _) -> pure (Left ("could not inspect candidate parent: " <> err))
    (_, Left err) -> pure (Left ("could not inspect candidate tree: " <> err))
  where
    readEntry (key, path, version, readBody) = ((key, path, version),) <$> readBody

-- | The overlay packages a passed gate could observe in its smoked tree.
data ObservableSet
  = -- | The tree could not be read: every path counts as observable.
    ObserveAll
  | -- | The unit's package and every overlay package reached from it.
    ObservePackages (Set PackageKey)
  deriving (Eq, Show)

-- | The unit's own package plus the overlay packages it reaches transitively
-- through the dependencies of every retained non-live ebuild in the smoked
-- tree. Reading every retained ebuild rather than the gated one only widens
-- the set. Any unreadable or unparseable ebuild makes everything observable.
observableSet :: CommandRunner -> FilePath -> Text -> PackageKey -> IO ObservableSet
observableSet run root tree unit =
  readCommittedEbuilds run root tree >>= \case
    Left _ -> pure ObserveAll
    Right entries -> do
      let keys = Set.fromList [key | (key, _, _, _) <- entries]
          readers =
            Map.fromListWith
              (<>)
              [(key, [readBody]) | (key, _, version, readBody) <- entries, not (isLivePackageVersion version)]
          walk seen [] = pure (Just seen)
          walk seen (key : rest)
            | key `Set.member` seen = walk seen rest
            | otherwise = do
                bodies <- sequence (Map.findWithDefault [] key readers)
                case traverse (>>= parseConsumerNeeds keys key) bodies of
                  Left _ -> pure Nothing
                  Right needs -> walk (Set.insert key seen) ([oaKey atom | need <- concat needs, atom <- needAtoms need] <> rest)
      maybe ObserveAll ObservePackages <$> walk Set.empty [unit]

-- | Whether a changed overlay-relative path could be seen by a gate with the
-- given observable set. @\<category\>/\<pn\>/...@ and
-- @metadata/md5-cache/\<category\>/\<pn\>-\<pv\>@ belong to a package; every
-- other path, including anything that does not parse as one of those shapes,
-- is shared and always observable.
observablePath :: ObservableSet -> FilePath -> Bool
observablePath ObserveAll _ = True
observablePath (ObservePackages keys) path =
  case splitDirectories path of
    ["metadata", "md5-cache", cat, entry]
      | isCategory cat,
        Just (pn, _) <- parseEbuildFileName (entry <> ".ebuild") ->
          mkPackageKey (T.pack cat) (T.pack pn) `Set.member` keys
    cat : pn : _ : _
      | isCategory cat,
        validName pn ->
          mkPackageKey (T.pack cat) (T.pack pn) `Set.member` keys
    _ -> True
  where
    isCategory cat =
      not (skipRootEntry cat) && validName cat && ('-' `elem` cat || cat == "virtual")
    validName name = not (null name) && take 1 name /= "." && '/' `notElem` name

-- | The first path in the list that a gate with this set could observe.
firstObservableChange :: ObservableSet -> [FilePath] -> Maybe FilePath
firstObservableChange observable = find (observablePath observable)

-- | Observe a single committed parent for early provider decisions.
committedProviderInputs :: CommandRunner -> FilePath -> PackageKey -> IO (Either Text (Map PackageKey [ProviderVer], [DepNeed]))
committedProviderInputs run root provider = runExceptT $ do
  parent <- ExceptT (gitRevParseHead run root)
  entries <- ExceptT (readCommittedEbuilds run root parent)
  let keys = Set.fromList [key | (key, _, _, _) <- entries]
  ready <- traverse readEntry [entry | entry@(_, _, version, _) <- entries, not (isLivePackageVersion version)]
  let pvs = Map.fromListWith (<>) [(key, [ver]) | (key, ver, _) <- ready]
  needs <-
    either throwE pure . sequence $
      [ parseConsumerNeeds keys key body
      | (key, _, body) <- ready,
        key /= provider
      ]
  pure (pvs, concat needs)
  where
    readEntry (key, path, version, readBody) = do
      body <- ExceptT (fmap (either (Left . ((T.pack path <> ": ") <>)) Right) readBody)
      pure (key, ProviderVer version (parseEbuildSlot body == "0"), body)

committedKeepPVs :: CommandRunner -> FilePath -> PackageKey -> [EbuildVersion] -> IO (Either Text [EbuildVersion])
committedKeepPVs run root provider unique = fmap keep <$> committedProviderInputs run root provider
  where
    keep (providers, needs) =
      let pvs key = Map.findWithDefault [] key providers
       in keepProviderPVs provider unique (pvs provider) pvs needs

committedRenamePlan :: CommandRunner -> FilePath -> PackageKey -> EbuildVersion -> EbuildVersion -> Text -> IO (Either Text GitMvRenamePlan)
committedRenamePlan run root provider old new body = do
  observed <- committedProviderInputs run root provider
  pure $ do
    (providers, needs) <- observed
    let pvs key = Map.findWithDefault [] key providers
        current = pvs provider
        relevant = filter (\need -> needMentions provider need && pvsSatisfyNeed pvs need) needs
        withReplacement newSlot oldPin key
          | key == provider = ProviderVer new newSlot : oldPin <> filter ((/= old) . pvVersion) current
          | otherwise = pvs key
        renamed = withReplacement (parseEbuildSlot body == "0") []
        addKeep = withReplacement True [ProviderVer old False]
    case filter (not . pvsSatisfyNeed renamed) relevant of
      [] -> Right GitMvRenameNewest
      broken@(need : _)
        | all (any (isExactBunBinPin provider old) . needAtoms) broken,
          all (pvsSatisfyNeed addKeep) relevant ->
            Right GitMvAddKeepPin
        | otherwise ->
            Left (packageKeyText provider <> ": GitMv rename-away would leave overlay-internal atom " <> T.intercalate " or " (map prettyOverlayAtom (needAtoms need)) <> " unsatisfied; not renaming")

listOverlayPackageKeys :: InTree -> FilePath -> IO (Either Text (Set PackageKey))
listOverlayPackageKeys tree overlayRoot = do
  exists <- doesDirectoryExist overlayRoot
  if not exists
    then pure (Right Set.empty)
    else do
      eEntries <- tryEbuild overlayRoot (listEbuildNames tree overlayRoot)
      case eEntries of
        Left err -> pure (Left err)
        Right entries -> do
          eKeys <- mapM (categoryKeys tree overlayRoot) entries
          pure $ case sequence eKeys of
            Left err -> Left err
            Right keys -> Right (Set.fromList (concat keys))

categoryKeys :: InTree -> FilePath -> FilePath -> IO (Either Text [PackageKey])
categoryKeys tree overlayRoot cat = do
  let catPath = overlayRoot </> cat
  isDir <- doesDirectoryExist catPath
  if not isDir || skipRootEntry cat
    then pure (Right [])
    else do
      eChildren <- tryEbuild catPath (listEbuildNames tree catPath)
      case eChildren of
        Left err -> pure (Left err)
        Right children -> do
          eKeys <- mapM (packageKeyIfEbuilds tree overlayRoot cat) children
          pure $ case sequence eKeys of
            Left err -> Left err
            Right keys -> Right (catMaybes keys)

skipRootEntry :: FilePath -> Bool
skipRootEntry name =
  name `elem` ["metadata", "profiles", "eclass", "licenses", "scripts", ".git"]

packageKeyIfEbuilds ::
  InTree ->
  FilePath ->
  FilePath ->
  FilePath ->
  IO (Either Text (Maybe PackageKey))
packageKeyIfEbuilds tree overlayRoot cat pkg = do
  let pkgPath = overlayRoot </> cat </> pkg
  isDir <- doesDirectoryExist pkgPath
  if not isDir
    then pure (Right Nothing)
    else do
      eFiles <- tryEbuild pkgPath (listEbuildNames tree pkgPath)
      pure $ case eFiles of
        Left err -> Left err
        Right files ->
          Right $
            if any (\f -> ".ebuild" `T.isSuffixOf` T.pack f) files
              then Just (mkPackageKey (T.pack cat) (T.pack pkg))
              else Nothing

listNonLiveProviderPVs ::
  InTree ->
  FilePath ->
  PackageKey ->
  IO (Either Text [EbuildVersion])
listNonLiveProviderPVs tree overlayRoot key =
  fmap (map pvVersion) <$> listNonLiveProviders tree overlayRoot key

listNonLiveProviders ::
  InTree ->
  FilePath ->
  PackageKey ->
  IO (Either Text [ProviderVer])
listNonLiveProviders tree overlayRoot key =
  case splitPackageKey key of
    Nothing -> pure (Right [])
    Just (cat, pn) -> do
      let pkgDir = overlayRoot </> T.unpack cat </> T.unpack pn
      exists <- doesDirectoryExist pkgDir
      if not exists
        then pure (Right [])
        else do
          eNames <- tryEbuild pkgDir (listEbuildNames tree pkgDir)
          case eNames of
            Left err -> pure (Left err)
            Right names -> foldProviderNames tree pkgDir pn [] names

foldProviderNames ::
  InTree ->
  FilePath ->
  Text ->
  [ProviderVer] ->
  [FilePath] ->
  IO (Either Text [ProviderVer])
foldProviderNames _ _ _ acc [] = pure (Right (reverse acc))
foldProviderNames tree pkgDir pn acc (n : ns) =
  case parseEbuildFileName n of
    Just (pkg, verStr)
      | T.pack pkg == pn -> do
          let v = parseEbuildVersion (T.pack verStr)
          if isLivePackageVersion v
            then foldProviderNames tree pkgDir pn acc ns
            else do
              eBody <- readEbuildEither tree (pkgDir </> n)
              case eBody of
                Left err -> pure (Left err)
                Right body ->
                  foldProviderNames
                    tree
                    pkgDir
                    pn
                    (ProviderVer v (parseEbuildSlot body == "0") : acc)
                    ns
    _ -> foldProviderNames tree pkgDir pn acc ns

readPackageEbuildBodies ::
  InTree ->
  FilePath ->
  PackageKey ->
  [EbuildVersion] ->
  IO (Either Text [(EbuildVersion, Text)])
readPackageEbuildBodies tree overlayRoot key wanted =
  case splitPackageKey key of
    Nothing -> pure (Right [])
    Just (cat, pn) -> do
      let pkgDir = overlayRoot </> T.unpack cat </> T.unpack pn
      exists <- doesDirectoryExist pkgDir
      if not exists
        then pure (Right [])
        else do
          eNames <- tryEbuild pkgDir (listEbuildNames tree pkgDir)
          case eNames of
            Left err -> pure (Left err)
            Right names -> foldBodies tree pkgDir pn wanted [] names

foldBodies ::
  InTree ->
  FilePath ->
  Text ->
  [EbuildVersion] ->
  [(EbuildVersion, Text)] ->
  [FilePath] ->
  IO (Either Text [(EbuildVersion, Text)])
foldBodies _ _ _ _ acc [] = pure (Right (reverse acc))
foldBodies tree pkgDir pn wanted acc (n : ns) =
  case parseEbuildFileName n of
    Just (pkg, verStr)
      | T.pack pkg == pn -> do
          let v = parseEbuildVersion (T.pack verStr)
          if any (samePV v) wanted && not (isLivePackageVersion v)
            then do
              eBody <- readEbuildEither tree (pkgDir </> n)
              case eBody of
                Left err -> pure (Left err)
                Right body -> foldBodies tree pkgDir pn wanted ((v, body) : acc) ns
            else foldBodies tree pkgDir pn wanted acc ns
    _ -> foldBodies tree pkgDir pn wanted acc ns

-- | Remaining consumer ebuild bodies: selected packages use planned remaining
-- PVs (on-disk files only); unselected packages use on-disk non-live ebuilds.
remainingConsumerBodies ::
  Maybe AtomClosureSession ->
  InTree ->
  FilePath ->
  Set PackageKey ->
  PackageKey ->
  IO (Either Text [(PackageKey, Text)])
remainingConsumerBodies mSession tree overlayRoot overlayKeys self = do
  let others = Set.toList (Set.delete self overlayKeys)
  eAll <- mapM (bodiesFor tree overlayRoot mSession) others
  pure $ concat <$> sequence eAll

bodiesFor ::
  InTree ->
  FilePath ->
  Maybe AtomClosureSession ->
  PackageKey ->
  IO (Either Text [(PackageKey, Text)])
bodiesFor tree overlayRoot mSession key = do
  eDisk <- listNonLiveProviderPVs tree overlayRoot key
  case eDisk of
    Left err -> pure (Left err)
    Right disk -> do
      let remaining = case mSession of
            Just s -> Map.findWithDefault disk key (acsPlannedRemaining s)
            Nothing -> disk
          -- Only PVs that exist on disk (do not invent).
          onDiskRemaining = [p | p <- remaining, any (samePV p) disk]
      ePairs <- readPackageEbuildBodies tree overlayRoot key onDiskRemaining
      pure $ case ePairs of
        Left err -> Left err
        Right pairs -> Right [(key, body) | (_, body) <- pairs]

parseBodiesNeeds ::
  Set PackageKey ->
  [(PackageKey, Text)] ->
  Either Text [DepNeed]
parseBodiesNeeds overlayKeys = fmap concat . mapM one
  where
    one (k, body) = parseConsumerNeeds overlayKeys k body

-- | Reverse-dep keep-set for a provider after successful planned-PV apply.
keepPVsForProvider ::
  Maybe AtomClosureSession ->
  InTree ->
  FilePath ->
  PackageKey ->
  [EbuildVersion] ->
  IO (Either Text [EbuildVersion])
keepPVsForProvider mSession tree overlayRoot provider unique = do
  eKeys <- listOverlayPackageKeys tree overlayRoot
  case eKeys of
    Left err -> pure (Left err)
    Right overlayKeys -> do
      eDiskP <- listNonLiveProviders tree overlayRoot provider
      case eDiskP of
        Left err -> pure (Left err)
        Right diskP -> do
          eBodies <-
            remainingConsumerBodies mSession tree overlayRoot overlayKeys provider
          case eBodies of
            Left err -> pure (Left err)
            Right bodies ->
              case parseBodiesNeeds overlayKeys bodies of
                Left err -> pure (Left err)
                Right needs -> do
                  eOther <- currentPvs tree overlayRoot overlayKeys
                  case eOther of
                    Left err -> pure (Left err)
                    Right otherPvs -> do
                      let pvsOf k =
                            case mSession of
                              Just s
                                | Just ps <- Map.lookup k (acsPlannedRemaining s) ->
                                    asSlotZero ps
                              _ -> otherPvs k
                      pure (Right (keepProviderPVs provider unique diskP pvsOf needs))

------------------------------------------------------------------------
-- Session / wait
------------------------------------------------------------------------

plannedRemainingFromWork ::
  InTree ->
  FilePath ->
  PackageKey ->
  EbuildVersion ->
  -- | @Left@ unique PVs (DepsAndAssets) or @Right@ GitMv remote.
  Either [EbuildVersion] EbuildVersion ->
  IO (Either Text [EbuildVersion])
plannedRemainingFromWork tree overlayRoot key local = \case
  Left unique -> pure (Right unique)
  Right remote -> do
    eDisk <- listNonLiveProviderPVs tree overlayRoot key
    case eDisk of
      Left err -> pure (Left err)
      Right disk -> do
        eKeep <- bunBinWouldKeepPin tree overlayRoot key local remote
        case eKeep of
          Left err -> pure (Left err)
          Right keepOld ->
            let siblings = [p | p <- disk, not (samePV p local)]
                kept = [local | keepOld]
             in pure (Right (nubOrd (siblings ++ kept ++ [remote])))

-- | Best-effort parse: bun-bin exact pin on Old means GitMv will add-keep.
-- An unreadable ebuild is 'Left' and names the path.
bunBinWouldKeepPin ::
  InTree ->
  FilePath ->
  PackageKey ->
  EbuildVersion ->
  EbuildVersion ->
  IO (Either Text Bool)
bunBinWouldKeepPin _ _ provider _ _
  | provider /= bunBinKey = pure (Right False)
bunBinWouldKeepPin tree overlayRoot provider old new = do
  eKeys <- listOverlayPackageKeys tree overlayRoot
  case eKeys of
    Left err -> pure (Left err)
    Right overlayKeys -> do
      eDisk <- listNonLiveProviders tree overlayRoot provider
      case eDisk of
        Left err -> pure (Left err)
        Right disk -> do
          eBodies <-
            remainingConsumerBodies Nothing tree overlayRoot overlayKeys provider
          case eBodies of
            Left err -> pure (Left err)
            Right bodies ->
              case parseBodiesNeeds overlayKeys bodies of
                Left _ -> pure (Right False)
                Right needs -> do
                  eOther <- currentPvs tree overlayRoot overlayKeys
                  case eOther of
                    Left err -> pure (Left err)
                    Right otherPvs ->
                      pure $
                        Right $
                          case renameAwayUnsatisfied provider disk old new otherPvs needs of
                            Just atom -> isExactBunBinPin provider old atom
                            Nothing -> False

mkAtomClosureSession ::
  Map PackageKey [EbuildVersion] ->
  Set PackageKey ->
  Map PackageKey AtomClosureTerminal ->
  IO AtomClosureSession
mkAtomClosureSession remaining selected prefilled = do
  gates <-
    Map.fromList
      <$> mapM
        ( \k -> do
            v <- newEmptyMVar
            for_ (Map.lookup k prefilled) (putMVar v)
            pure (k, v)
        )
        (Set.toList selected)
  waiting <- newMVar Map.empty
  rel <- newIORef (pure ())
  acq <- newIORef (pure ())
  diskWait <- newIORef (\_ _ -> pure ())
  pure
    AtomClosureSession
      { acsPlannedRemaining = remaining,
        acsGates = gates,
        acsWaiting = waiting,
        acsSlotRelease = rel,
        acsSlotAcquire = acq,
        acsDiskWait = diskWait
      }

wireAtomClosureSlots :: AtomClosureSession -> IO () -> IO () -> IO ()
wireAtomClosureSlots session release acquire = do
  writeIORef (acsSlotRelease session) release
  writeIORef (acsSlotAcquire session) acquire

wireAtomClosureDiskWait :: AtomClosureSession -> (PackageKey -> Set PackageKey -> IO ()) -> IO ()
wireAtomClosureDiskWait session = writeIORef (acsDiskWait session)

recordAtomClosureTerminal ::
  Maybe AtomClosureSession ->
  PackageKey ->
  AtomClosureTerminal ->
  IO ()
recordAtomClosureTerminal Nothing _ _ = pure ()
recordAtomClosureTerminal (Just session) key term =
  case Map.lookup key (acsGates session) of
    Nothing -> pure ()
    Just gate -> void (tryPutMVar gate term)

-- | One closure observation. Does not wait and does not publish.
data AtomClosureObserve
  = AtomClosureSatisfied
  | AtomClosureWait PackageKey
  | AtomClosureRefuse Text
  deriving (Eq, Show)

observeAtomClosure ::
  InTree ->
  Maybe AtomClosureSession ->
  FilePath ->
  PackageKey ->
  Text ->
  Set PackageKey ->
  IO (Either Text AtomClosureObserve)
observeAtomClosure tree mSession overlayRoot consumer body waited = do
  eKeys <- listOverlayPackageKeys tree overlayRoot
  case eKeys of
    Left err -> pure (Left (atomClosureParseMessage consumer err))
    Right overlayKeys ->
      case parseConsumerNeeds overlayKeys consumer body of
        Left err -> pure (Left err)
        Right needs -> do
          ePvs <- currentPvs tree overlayRoot overlayKeys
          pure (observeNeeds mSession consumer waited needs <$> ePvs)

observeCommittedAtomClosure ::
  CommandRunner ->
  Maybe AtomClosureSession ->
  FilePath ->
  PackageKey ->
  Text ->
  Set PackageKey ->
  IO (Either Text AtomClosureObserve)
observeCommittedAtomClosure run session root consumer body waited = runExceptT $ do
  parent <- ExceptT (gitRevParseHead run root)
  entries <- ExceptT (readCommittedEbuilds run root parent)
  let keys = Set.fromList [key | (key, _, _, _) <- entries]
  needs <- either throwE pure (parseConsumerNeeds keys consumer body)
  let required = Set.fromList (map oaKey (concatMap needAtoms needs))
  providers <- traverse readProvider [entry | entry@(key, _, version, _) <- entries, key `Set.member` required, not (isLivePackageVersion version)]
  let pvs = Map.fromListWith (<>) providers
  pure (observeNeeds session consumer waited needs (\key -> Map.findWithDefault [] key pvs))
  where
    readProvider (key, path, version, readBody) = do
      text <- ExceptT (fmap (either (Left . ((T.pack path <> ": ") <>)) Right) readBody)
      pure (key, [ProviderVer version (parseEbuildSlot text == "0")])

observeNeeds :: Maybe AtomClosureSession -> PackageKey -> Set PackageKey -> [DepNeed] -> (PackageKey -> [ProviderVer]) -> AtomClosureObserve
observeNeeds session consumer waited needs pvs =
  case find (not . pvsSatisfyNeed pvs) needs of
    Nothing -> AtomClosureSatisfied
    Just need ->
      case waitableAtom session waited need of
        WaitRefuse atom -> AtomClosureRefuse (atomClosureRefuseMessage consumer atom)
        WaitProvider key -> AtomClosureWait key
        WaitAlreadyDone atom -> AtomClosureRefuse (atomClosureRefuseMessage consumer atom)

-- | Wait outside the ebuild exclusion and outside the overlay git lock.
awaitAtomProvider ::
  Maybe AtomClosureSession ->
  MultiHandle PackageKey ->
  PackageKey ->
  PackageKey ->
  IO (Either Text ())
awaitAtomProvider = waitForProvider

data WaitChoice
  = WaitProvider PackageKey
  | WaitRefuse OverlayAtom
  | WaitAlreadyDone OverlayAtom

waitableAtom ::
  Maybe AtomClosureSession ->
  Set PackageKey ->
  DepNeed ->
  WaitChoice
waitableAtom mSession waited need =
  let atoms = needAtoms need
      fallback =
        case atoms of
          (a : _) -> a
          [] -> unversionedAtom (PackageKey "unknown/unknown")
      choices = map (atomWaitChoice mSession waited) atoms
   in case [p | WaitProvider p <- choices] of
        (p : _) -> WaitProvider p
        []
          | any isAlreadyDone choices -> WaitAlreadyDone fallback
          | otherwise -> WaitRefuse fallback

isAlreadyDone :: WaitChoice -> Bool
isAlreadyDone WaitAlreadyDone {} = True
isAlreadyDone _ = False

atomWaitChoice ::
  Maybe AtomClosureSession ->
  Set PackageKey ->
  OverlayAtom ->
  WaitChoice
atomWaitChoice Nothing _ atom = WaitRefuse atom
atomWaitChoice (Just session) waited atom =
  let provider = oaKey atom
      planned = Map.findWithDefault [] provider (acsPlannedRemaining session)
      inSelection = Map.member provider (acsGates session)
      plannedOk = any (atomMatchesPV atom) planned
   in if not inSelection || not plannedOk
        then WaitRefuse atom
        else
          if provider `Set.member` waited
            then WaitAlreadyDone atom
            else WaitProvider provider

currentPvs ::
  InTree ->
  FilePath ->
  Set PackageKey ->
  IO (Either Text (PackageKey -> [ProviderVer]))
currentPvs tree overlayRoot overlayKeys = do
  ePairs <-
    mapM
      ( \k -> do
          eVers <- listNonLiveProviders tree overlayRoot k
          pure $ (k,) <$> eVers
      )
      (Set.toList overlayKeys)
  pure $ case sequence ePairs of
    Left err -> Left err
    Right pairs ->
      let m = Map.fromList pairs
       in Right (\k -> Map.findWithDefault [] k m)

waitForProvider ::
  Maybe AtomClosureSession ->
  MultiHandle PackageKey ->
  PackageKey ->
  PackageKey ->
  IO (Either Text ())
waitForProvider Nothing _ consumer provider =
  pure (Left (atomClosureRefuseMessage consumer (unversionedAtom provider)))
waitForProvider (Just session) mh consumer provider =
  case Map.lookup provider (acsGates session) of
    Nothing ->
      pure (Left (atomClosureRefuseMessage consumer (unversionedAtom provider)))
    Just gate -> do
      -- If already terminal, do not occupy wait chrome / slots.
      already <- tryReadMVar gate
      case already of
        Just TerminalOverlayFail ->
          pure (Left (atomClosureProviderFailedMessage consumer provider))
        Just (TerminalOverlayCycle msg) -> pure (Left msg)
        Just TerminalOverlayOk -> pure (Right ())
        Nothing -> do
          cycleOrWait <-
            modifyMVar (acsWaiting session) $ \waiting ->
              case waitCycleWithEdge waiting consumer provider of
                Just cyc -> do
                  let msg = prettyWaitCycle cyc
                  failCycle session cyc msg
                  pure (waiting, Left msg)
                Nothing ->
                  pure (Map.insert consumer provider waiting, Right ())
          case cycleOrWait of
            Left err -> pure (Left err)
            Right () -> do
              mhWait mh consumer (atomClosureWaitReason provider)
              join (readIORef (acsSlotRelease session))
              notify <- readIORef (acsDiskWait session)
              term <- bracket_ (notify consumer (Set.singleton provider)) (notify consumer Set.empty) (readMVar gate)
              join (readIORef (acsSlotAcquire session))
              modifyMVar (acsWaiting session) $ \w ->
                pure (Map.delete consumer w, ())
              mhStart mh consumer
              pure $ case term of
                TerminalOverlayOk -> Right ()
                TerminalOverlayFail ->
                  Left (atomClosureProviderFailedMessage consumer provider)
                TerminalOverlayCycle msg -> Left msg

unversionedAtom :: PackageKey -> OverlayAtom
unversionedAtom k =
  OverlayAtom {oaKey = k, oaOp = OpUnversioned, oaVersion = Nothing}

failCycle :: AtomClosureSession -> [PackageKey] -> Text -> IO ()
failCycle session keys msg =
  for_
    keys
    ( \k ->
        recordAtomClosureTerminal
          (Just session)
          k
          (TerminalOverlayCycle msg)
    )

------------------------------------------------------------------------
-- Overlay-write / GitMv guards
------------------------------------------------------------------------

guardGitMvRenameAway ::
  InTree ->
  Maybe AtomClosureSession ->
  FilePath ->
  PackageKey ->
  EbuildVersion ->
  EbuildVersion ->
  IO (Either Text GitMvRenamePlan)
guardGitMvRenameAway tree mSession overlayRoot provider old new = do
  eKeys <- listOverlayPackageKeys tree overlayRoot
  case eKeys of
    Left err -> pure (Left err)
    Right overlayKeys -> do
      eDisk <- listNonLiveProviders tree overlayRoot provider
      case eDisk of
        Left err -> pure (Left err)
        Right disk -> do
          eBodies <-
            remainingConsumerBodies mSession tree overlayRoot overlayKeys provider
          case eBodies of
            Left err -> pure (Left err)
            Right bodies ->
              case parseBodiesNeeds overlayKeys bodies of
                Left err -> pure (Left err)
                Right needs -> do
                  eOther <- currentPvs tree overlayRoot overlayKeys
                  case eOther of
                    Left err -> pure (Left err)
                    Right otherPvs -> do
                      -- Selected packages: planned remaining overrides current disk.
                      let pvsOf k =
                            case mSession of
                              Just s
                                | Just ps <- Map.lookup k (acsPlannedRemaining s) ->
                                    asSlotZero ps
                              _ -> otherPvs k
                      pure $
                        case renameAwayUnsatisfied provider disk old new pvsOf needs of
                          Nothing -> Right GitMvRenameNewest
                          Just atom
                            | isExactBunBinPin provider old atom -> Right GitMvAddKeepPin
                            | otherwise ->
                                Left $
                                  packageKeyText provider
                                    <> ": GitMv rename-away would leave overlay-internal atom "
                                    <> prettyOverlayAtom atom
                                    <> " unsatisfied; not renaming"
