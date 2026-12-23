#!/bin/sh
set -eu

source_file=${1:?pass the locked Oban 2.24.2 Testing source}
printf '%s  %s\n' 48b4ae6373423b59d314ac799770329af33102d499ffc48c75701cf87b099320 "$source_file" |
  sha256sum -c -

normalized=$(mktemp)
trap 'rm -f "$normalized"' EXIT
# Both uses pass these keys to Keyword.split/2, which tests membership only.
sed 's/|> Map.keys()$/|> Map.keys() |> Enum.sort()/' "$source_file" > "$normalized"
printf '%s  %s\n' 5c0da95212b4fff4e5ad695c25f5dcd05f62b1ab359847ab3423f61fd5c3bd2c "$normalized" |
  sha256sum -c -
cat "$normalized" > "$source_file"
