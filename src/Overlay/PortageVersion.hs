{-# LANGUAGE OverloadedStrings #-}

-- | Versions with suffixes, such as @6.0_p29@, in the order of the Package
-- Manager Specification. "Overlay.Version" orders the versions that the
-- manager plans, which have numbers only.
module Overlay.PortageVersion
  ( PortageVersion,
    parsePortageVersion,
    withoutRevision,
  )
where

import Control.Monad (guard)
import Data.Char (isAsciiLower, isDigit)
import Data.Foldable (asum)
import Data.List.NonEmpty (NonEmpty (..), nonEmpty)
import Data.Text (Text)
import Data.Text qualified as T

data PortageVersion = PortageVersion
  { pvNumbers :: NonEmpty Text,
    -- | The letter behind the numbers, or nothing.
    pvLetter :: Text,
    pvSuffixes :: [(Suffix, Integer)],
    pvRevision :: Integer
  }
  deriving (Show)

-- | 'End' is where a version has no further suffix: @1.0_rc1@ comes before
-- @1.0@, and @1.0_p1@ after it.
data Suffix = Alpha | Beta | Pre | Rc | End | Patch
  deriving (Eq, Ord, Show)

instance Eq PortageVersion where
  a == b = compare a b == EQ

instance Ord PortageVersion where
  compare a b =
    compareNumbers (pvNumbers a) (pvNumbers b)
      <> compare (pvLetter a) (pvLetter b)
      <> compare (suffixes a) (suffixes b)
      <> compare (pvRevision a) (pvRevision b)
    where
      suffixes v = pvSuffixes v <> [(End, 0)]

-- | The first numbers compare as whole numbers. A later one with a leading
-- zero compares like the digits behind a decimal point.
compareNumbers :: NonEmpty Text -> NonEmpty Text -> Ordering
compareNumbers (a :| as) (b :| bs) = compare (wholeNumber a) (wholeNumber b) <> rest as bs
  where
    rest (x : xs) (y : ys) = part x y <> rest xs ys
    rest xs ys = compare (length xs) (length ys)
    part x y
      | any ("0" `T.isPrefixOf`) [x, y] = compare (fraction x) (fraction y)
      | otherwise = compare (wholeNumber x) (wholeNumber y)
    fraction = T.dropWhileEnd (== '0')

-- | The value of digits only. No digits count as zero.
wholeNumber :: Text -> Integer
wholeNumber = T.foldl' (\n c -> n * 10 + toInteger (fromEnum c - fromEnum '0')) 0

-- | 'Nothing' for text that is no version.
parsePortageVersion :: Text -> Maybe PortageVersion
parsePortageVersion t = do
  let (base, revision) = splitRevision t
  numbers :| suffixes <- nonEmpty (T.splitOn "_" base)
  let (digits, letter) = splitLetter numbers
  parts <- nonEmpty (T.splitOn "." digits)
  guard (all isNumber parts)
  PortageVersion parts letter <$> traverse suffix suffixes <*> pure revision
  where
    splitLetter numbers = case T.unsnoc numbers of
      Just (rest, c) | isAsciiLower c -> (rest, T.singleton c)
      _ -> (numbers, "")

splitRevision :: Text -> (Text, Integer)
splitRevision t = case T.breakOnEnd "-r" t of
  (before, revision) | Just base <- T.stripSuffix "-r" before, isNumber revision -> (base, wholeNumber revision)
  _ -> (t, 0)

suffix :: Text -> Maybe (Suffix, Integer)
suffix s = asum (map kind [("alpha", Alpha), ("beta", Beta), ("pre", Pre), ("rc", Rc), ("p", Patch)])
  where
    kind (name, value) = do
      digits <- T.stripPrefix name s
      (value, wholeNumber digits) <$ guard (T.all isDigit digits)

isNumber :: Text -> Bool
isNumber n = not (T.null n) && T.all isDigit n

withoutRevision :: PortageVersion -> PortageVersion
withoutRevision v = v {pvRevision = 0}
