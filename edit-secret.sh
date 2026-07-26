#!/usr/bin/env bash

set -euo pipefail
umask 077

if [[ $# -ne 1 || -z $1 ]]; then
  echo "Usage: $0 <secret-name>" >&2
  exit 2
fi

name=$1
if [[ $name == */* || $name == "." || $name == ".." ]]; then
  echo "Secret name must not contain path components" >&2
  exit 2
fi

: "${EDITOR:?EDITOR must be set}"

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
secret_dir="$script_dir/secrets"
secret="$secret_dir/$name.age"
recipients="$secret_dir/recipients"
identity="$HOME/.ssh/id_ed25519"

if [[ ! -r $recipients ]]; then
  echo "Recipients file is not readable: $recipients" >&2
  exit 1
fi

if [[ ! -d /dev/shm || ! -w /dev/shm ]]; then
  echo "/dev/shm is unavailable; refusing to store plaintext on disk" >&2
  exit 1
fi

plaintext=$(mktemp "/dev/shm/edit-secret.XXXXXX")
ciphertext=
cleanup() {
  rm -f -- "$plaintext"
  if [[ -n $ciphertext ]]; then
    rm -f -- "$ciphertext"
  fi
}
trap cleanup EXIT HUP INT TERM

if [[ -e $secret ]]; then
  rage --decrypt --identity "$identity" "$secret" >"$plaintext"
fi

TMPDIR=/dev/shm "$EDITOR" "$plaintext"

ciphertext=$(mktemp "$secret_dir/.$name.age.XXXXXX")
rage --encrypt --recipients-file "$recipients" "$plaintext" >"$ciphertext"
mv -f -- "$ciphertext" "$secret"
ciphertext=
