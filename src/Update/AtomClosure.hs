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
import Control.Monad (join, unless, void, when)
import Control.Monad.Trans.Except (ExceptT (..), except, runExceptT, throwE)
import Data.Bifunctor (first)
import Data.Containers.ListUtils (nubOrd)
import Data.Either (fromRight, rights)
import Data.Foldable (find, for_, traverse_)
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
import Update.DependText (AtomParts (..), DependToken (..), atomParts, dependTokens, expandDependFamily)
import Update.EbuildText (inEbuild, parseEbuildSlot)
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

-- | Retained provider ebuild PV plus whether @SLOT@ is @0@ (or omitted). An
-- error when @SLOT@ cannot be read; see 'readableSlots'.
data ProviderVer = ProviderVer
  { pvVersion :: EbuildVersion,
    pvSlotZero :: Either Text Bool
  }
  deriving (Eq, Show)

-- | GitMv mutation after the rename-away guard.
data GitMvRenamePlan
  = GitMvRenameNewest
  | GitMvAddKeepPin
  deriving (Eq, Show)

asSlotZero :: [EbuildVersion] -> [ProviderVer]
asSlotZero = map (`ProviderVer` Right True)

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
      | not (slotMatters atom) = True
      | otherwise = fromRight False (pvSlotZero pv)

-- | Only a floor on bun-bin looks at the slot.
slotMatters :: OverlayAtom -> Bool
slotMatters atom = oaKey atom == bunBinKey && oaOp atom `notElem` [OpEq, OpApprox]

-- | Fails when a dependency on the provider has to know a slot that cannot be
-- read. A decision about the provider's versions must check it first.
readableSlots :: PackageKey -> (PackageKey -> [ProviderVer]) -> [DepNeed] -> Either Text ()
readableSlots provider pvs needs =
  when (any (any slotMatters . needAtoms) (filter (needMentions provider) needs)) $
    traverse_ pvSlotZero (pvs bunBinKey)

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
  ProviderVer new (Right True)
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

parseConsumerNeeds ::
  Set PackageKey ->
  PackageKey ->
  Text ->
  Either Text [DepNeed]
parseConsumerNeeds overlayKeys consumer body =
  case expandDependFamily body of
    Left err -> Left (atomClosureParseMessage consumer err)
    Right expanded -> parseDepString overlayKeys consumer expanded

------------------------------------------------------------------------
-- Dep string parser
------------------------------------------------------------------------

parseDepString ::
  Set PackageKey ->
  PackageKey ->
  Text ->
  Either Text [DepNeed]
parseDepString overlayKeys consumer txt = do
  -- A flag or @||@ and its group have white space between them.
  (items, rest) <- parseSeq overlayKeys consumer [t | t <- dependTokens txt, not (isGap t)]
  unless (null rest) $
    Left "unparseable DEPEND-family (unbalanced group)"
  pure (concat items)
  where
    isGap = \case
      DependGap _ -> True
      _ -> False

-- | Sequence of items until RParen or end. Each item yields zero or more needs.
parseSeq ::
  Set PackageKey ->
  PackageKey ->
  [DependToken] ->
  Either Text ([[DepNeed]], [DependToken])
parseSeq overlayKeys consumer = go []
  where
    go acc [] = Right (reverse acc, [])
    go acc (DependClose : rest) = Right (reverse acc, DependClose : rest)
    go acc toks = do
      (item, rest) <- parseItem overlayKeys consumer toks
      go (item : acc) rest

parseItem ::
  Set PackageKey ->
  PackageKey ->
  [DependToken] ->
  Either Text ([DepNeed], [DependToken])
parseItem overlayKeys consumer = \case
  [] -> Left "unparseable DEPEND-family (unexpected end)"
  (DependGap _ : rest) -> Right ([], rest)
  (DependAny : DependOpen : rest) -> do
    (inner, rest') <- parseSeq overlayKeys consumer rest
    case rest' of
      (DependClose : more) -> do
        let atoms = concatMap needAtoms (concat inner)
        if null atoms
          then Right ([], more)
          else Right ([NeedOr atoms], more)
      _ -> Left "unparseable DEPEND-family (unterminated || group)"
  (DependUse _ : DependOpen : rest) -> do
    -- USE over-approx: still required.
    (inner, rest') <- parseSeq overlayKeys consumer rest
    case rest' of
      (DependClose : more) -> Right (concat inner, more)
      _ -> Left "unparseable DEPEND-family (unterminated USE group)"
  (DependUse _ : rest) ->
    -- Flag token without a group; ignore.
    Right ([], rest)
  (DependOpen : rest) -> do
    (inner, rest') <- parseSeq overlayKeys consumer rest
    case rest' of
      (DependClose : more) -> Right (concat inner, more)
      _ -> Left "unparseable DEPEND-family (unterminated group)"
  (DependClose : _) -> Left "unparseable DEPEND-family (unexpected )"
  (DependWord w : rest) -> do
    mNeed <- classifyWord overlayKeys consumer w
    Right (maybeToList mNeed, rest)
  (DependAny : _) -> Left "unparseable DEPEND-family (|| without group)"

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

-- | The package that a refused token names.
atomKeyFromFail :: Text -> Maybe PackageKey
atomKeyFromFail tok = partsKey <$> atomParts tok

partsKey :: AtomParts -> PackageKey
partsKey p = uncurry mkPackageKey (T.drop 1 <$> T.breakOn "/" (apPackage p))

parseAtomToken :: Text -> Either AtomFail OverlayAtom
parseAtomToken raw = case atomParts raw of
  Nothing -> Left (AtomFailUnparseable raw)
  Just p
    | not (T.null (apBlocker p)) -> Left (AtomFailBlocker raw)
    | not (slotIsOmittedOrZero (T.drop 1 (apSlot p))) -> Left (AtomFailSlot raw)
    | otherwise -> OverlayAtom (partsKey p) <$> atomOp (apOperator p) (apVersion p) <*> traverse atomVersion (apVersion p)
  where
    atomOp operator version = case (operator, version) of
      ("", Nothing) -> Right OpUnversioned
      -- A version without an operator means exactly that version.
      ("", Just _) -> Right OpEq
      (">=", Just _) -> Right OpGe
      ("<=", Just _) -> Right OpLe
      (">", Just _) -> Right OpGt
      ("<", Just _) -> Right OpLt
      ("=", Just _) -> Right OpEq
      ("~", Just _) -> Right OpApprox
      _ -> Left (AtomFailUnknownOp raw)
    atomVersion version
      | T.null version || "*" `T.isSuffixOf` version = Left (AtomFailUnparseable raw)
      | otherwise = Right (parseEbuildVersion version)

slotIsOmittedOrZero :: Text -> Bool
slotIsOmittedOrZero s =
  let noEq = T.dropWhileEnd (== '=') s
      noSub = fst (T.breakOn "/" noEq)
   in T.null noEq || noSub == "0"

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
                    [(key, [providerVer version body]) | ((key, _, version), Right body) <- bodies]
                pvs key = Map.findWithDefault [] key providers
                keys = keySet before <> keySet entries
                parsed = [(path, body >>= parseConsumerNeeds keys key) | ((key, path, _), body) <- bodies]
                slotErrors =
                  [ (path, unreadable err)
                  | any (any (any slotMatters . needAtoms)) (rights (map snd parsed)),
                    ((key, path, version), Right body) <- bodies,
                    key == bunBinKey,
                    Left err <- [pvSlotZero (providerVer version body)]
                  ]
                unreadable err = "could not read or parse ebuild: " <> err
                findings (path, result) =
                  case result of
                    Left err -> [(path, unreadable err)]
                    Right needs ->
                      [ (path, "unsatisfied overlay dependency " <> T.intercalate " or " (map prettyOverlayAtom (needAtoms need)))
                      | need <- needs,
                        not (pvsSatisfyNeed pvs need)
                      ]
            pure (slotErrors <> concatMap findings parsed)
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

-- | A provider version as its ebuild describes it.
providerVer :: EbuildVersion -> Text -> ProviderVer
providerVer version body = ProviderVer version ((== "0") <$> parseEbuildSlot body)

-- | Like 'providerVer', with the file in the error.
providerVerIn :: FilePath -> EbuildVersion -> Text -> ProviderVer
providerVerIn path version body = ver {pvSlotZero = first (inEbuild path) (pvSlotZero ver)}
  where
    ver = providerVer version body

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
  except (readableSlots provider (\key -> Map.findWithDefault [] key pvs) (concat needs))
  pure (pvs, concat needs)
  where
    readEntry (key, path, version, readBody) = do
      body <- ExceptT (first (inEbuild path) <$> readBody)
      pure (key, providerVerIn path version body, body)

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
    let renamedVer = providerVer new body
        pvs key = Map.findWithDefault [] key providers
        current = pvs provider
        relevant = filter (\need -> needMentions provider need && pvsSatisfyNeed pvs need) needs
        withReplacement newVer oldPin key
          | key == provider = newVer : oldPin <> filter ((/= old) . pvVersion) current
          | otherwise = pvs key
        renamed = withReplacement renamedVer []
        addKeep = withReplacement (ProviderVer new (Right True)) [ProviderVer old (Right False)]
    first ((packageKeyText provider <> ": ") <>) (readableSlots provider renamed relevant)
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
                Right body -> foldProviderNames tree pkgDir pn (providerVerIn (pkgDir </> n) v body : acc) ns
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
                      pure (keepProviderPVs provider unique diskP pvsOf needs <$ readableSlots provider otherPvs needs)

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
                      pure . (<$ readableSlots provider otherPvs needs) $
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
  let pvs key = Map.findWithDefault [] key (Map.fromListWith (<>) providers)
  except (for_ (nubOrd (map oaKey (concatMap needAtoms needs))) (\provider -> readableSlots provider pvs needs))
  pure (observeNeeds session consumer waited needs pvs)
  where
    readProvider (key, path, version, readBody) = do
      text <- ExceptT (first (inEbuild path) <$> readBody)
      pure (key, [providerVerIn path version text])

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
                      pure . (readableSlots provider otherPvs needs >>) $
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
