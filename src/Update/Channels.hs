{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

-- | Release-channel planning for 'GitMvAndManifest' packages whose policy
-- names ordered channels. Pure: the caller fetches every channel's target
-- and reads the local versions and the overlay keep-set.
module Update.Channels
  ( ChannelTarget (..),
    ChannelLine (..),
    ChannelAhead (..),
    ChannelPlan (..),
    planChannels,
    channelRemovals,
    channelLabelText,
    channelOutdatedLines,
    channelAheadWarning,
    channelNeedsWork,
    channelRemaining,
    newestLocalFirst,
  )
where

import Data.List (sortBy)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Overlay.Version (EbuildVersion (..), comparePV, prettyVersion, samePV)

-- | What one channel's feed reports, in policy order.
data ChannelTarget = ChannelTarget
  { ctLabel :: Text,
    ctTarget :: EbuildVersion
  }
  deriving (Eq, Show)

-- | One apply unit: write @TO@ from the newest local body.
data ChannelLine = ChannelLine
  { clLabel :: Text,
    -- | The serving version (its newest revision).
    clFrom :: EbuildVersion,
    -- | The channel's target, without a revision.
    clTo :: EbuildVersion,
    -- | Delete every ebuild of @FROM@ in this unit's commit.
    clRetire :: Bool
  }
  deriving (Eq, Show)

-- | A channel whose target is older than the version serving it.
data ChannelAhead = ChannelAhead
  { caLabel :: Text,
    caLocal :: EbuildVersion,
    caRemote :: EbuildVersion
  }
  deriving (Eq, Show)

data ChannelPlan = ChannelPlan
  { -- | Serving version per channel, in policy order.
    cpServing :: [(Text, EbuildVersion)],
    cpAhead :: [ChannelAhead],
    -- | Distinct planned versions without revisions, in channel order.
    cpPlanned :: [EbuildVersion],
    -- | Channel lines, in policy order.
    cpLines :: [ChannelLine],
    -- | Local versions outside the planned set that no line starts from,
    -- ascending, before the overlay keep-set is applied.
    cpExtras :: [EbuildVersion]
  }
  deriving (Eq, Show)

-- | Plan the channels against the local non-live versions.
--
-- Local versions rank newest first, all revisions of one PV counting as
-- one version represented by its newest revision. Channel @i@ is served by
-- rank @i@, clamped to the oldest. A target older than its serving version
-- makes the channel ahead; the serving version then stands in for it. A
-- target that a local ebuild has at any revision is present. A channel
-- whose target is not present, is not ahead, and is not the target of an
-- earlier line gets a line.
planChannels :: [ChannelTarget] -> [EbuildVersion] -> Either Text ChannelPlan
planChannels targets locals
  | null targets = Left "no release channels"
  | otherwise = do
      ranked <- rankLocals locals
      effective <- mapM (resolve ranked) (zip [0 ..] targets)
      let serving = [(ctLabel t, s) | (t, s, _) <- effective]
          ahead =
            [ ChannelAhead (ctLabel t) s (ctTarget t)
            | (t, s, True) <- effective
            ]
          planned =
            nubSame
              [ if isAhead then stripRevision s else stripRevision (ctTarget t)
              | (t, s, isAhead) <- effective
              ]
          present v = any (samePV v) ranked
          wanted =
            [ (ctLabel t, s, stripRevision (ctTarget t))
            | (t, s, False) <- effective,
              not (present (ctTarget t))
            ]
          lineSpecs = dropRepeatedTargets wanted
          lines_ =
            [ ChannelLine
                { clLabel = lab,
                  clFrom = from,
                  clTo = to,
                  clRetire =
                    not (any (samePV from) planned)
                      && not (any (\(_, later, _) -> samePV later from) rest)
                }
            | (i, (lab, from, to)) <- zip [0 :: Int ..] lineSpecs,
              let rest = drop (i + 1) lineSpecs
            ]
          froms = [clFrom l | l <- lines_]
          extras =
            sortBy
              pvAscending
              [ v
              | v <- ranked,
                not (any (samePV v) planned),
                not (any (samePV v) froms)
              ]
      pure
        ChannelPlan
          { cpServing = serving,
            cpAhead = ahead,
            cpPlanned = planned,
            cpLines = lines_,
            cpExtras = map stripRevision extras
          }
  where
    resolve ranked (i, t) = do
      let s = servingAt ranked i
      case comparePV (ctTarget t) s of
        Just LT -> Right (t, s, True)
        Just _ -> Right (t, s, False)
        Nothing ->
          Left
            ( "incomparable versions: local="
                <> T.pack (show s)
                <> " remote="
                <> T.pack (show (ctTarget t))
                <> " ("
                <> ctLabel t
                <> ")"
            )
    dropRepeatedTargets = go []
      where
        go _ [] = []
        go seen (spec@(_, _, to) : more)
          | any (samePV to) seen = go seen more
          | otherwise = spec : go (to : seen) more

-- | The version at rank @i@, or the oldest when there are fewer.
servingAt :: [EbuildVersion] -> Int -> EbuildVersion
servingAt ranked i = case (drop i ranked, reverse ranked) of
  (s : _, _) -> s
  ([], oldest : _) -> oldest
  ([], []) -> Raw ""

-- | Distinct local PVs, newest first, each as its newest revision.
rankLocals :: [EbuildVersion] -> Either Text [EbuildVersion]
rankLocals locals
  | null locals = Left "no local versions to serve the release channels"
  | any isRaw locals =
      Left ("incomparable local version: " <> T.intercalate ", " [t | Raw t <- locals])
  | otherwise = Right (collapse (sortBy newestLocalFirst locals))
  where
    isRaw Raw {} = True
    isRaw _ = False
    collapse [] = []
    collapse (v : rest) = v : collapse (dropWhile (samePV v) rest)

-- | Newest first by PV, then by revision. Incomparable versions tie.
newestLocalFirst :: EbuildVersion -> EbuildVersion -> Ordering
newestLocalFirst a b = case comparePV b a of
  Just EQ -> compare (revisionOf b) (revisionOf a)
  Just o -> o
  Nothing -> EQ
  where
    revisionOf (Numeric _ r) = r
    revisionOf Raw {} = Nothing

-- | The non-live versions left once the plan is applied: each planned
-- version as the local ebuild that has it (newest revision), or as the new
-- version when no local ebuild has it yet.
channelRemaining :: ChannelPlan -> [EbuildVersion] -> [EbuildVersion]
channelRemaining plan locals =
  [ case sortBy newestLocalFirst (filter (samePV p) locals) of
      local : _ -> local
      [] -> p
  | p <- cpPlanned plan
  ]

-- | Removal lines: the extras the overlay keep-set does not hold.
channelRemovals :: ChannelPlan -> [EbuildVersion] -> [EbuildVersion]
channelRemovals plan keep =
  [v | v <- cpExtras plan, not (any (samePV v) keep)]

-- | Operator label, e.g. @(latest)@.
channelLabelText :: Text -> Text
channelLabelText lab = "(" <> lab <> ")"

-- | Labelled version-gap lines in policy order: @(label, FROM, TO)@.
channelOutdatedLines :: ChannelPlan -> [(Text, EbuildVersion, EbuildVersion)]
channelOutdatedLines plan =
  [(channelLabelText (clLabel l), clFrom l, clTo l) | l <- cpLines plan]

-- | The ahead warning for one channel, logged after @category/package: @.
channelAheadWarning :: ChannelAhead -> Text
channelAheadWarning a =
  caLabel a
    <> " channel is ahead of upstream ("
    <> prettyVersion (caLocal a)
    <> " > "
    <> prettyVersion (caRemote a)
    <> ")"

-- | Apply has a channel line or a removal to make.
channelNeedsWork :: ChannelPlan -> [EbuildVersion] -> Bool
channelNeedsWork plan keep =
  not (null (cpLines plan)) || not (null (channelRemovals plan keep))

stripRevision :: EbuildVersion -> EbuildVersion
stripRevision (Numeric comps _) = Numeric comps Nothing
stripRevision raw = raw

nubSame :: [EbuildVersion] -> [EbuildVersion]
nubSame = go []
  where
    go _ [] = []
    go seen (v : rest)
      | any (samePV v) seen = go seen rest
      | otherwise = v : go (v : seen) rest

pvAscending :: EbuildVersion -> EbuildVersion -> Ordering
pvAscending a b = fromMaybe EQ (comparePV a b)
