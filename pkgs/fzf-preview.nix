{
  lib,
  runCommand,
  writeShellApplication,
  file,
  bat,
  chafa,
}:
let
  pkg = writeShellApplication {
    name = "fzf-preview";
    runtimeInputs = [
      file
      bat
      chafa
    ];
    text = builtins.readFile ./fzf-preview.sh;
    passthru.tests.smoke = runCommand "test-fzf-preview" { } ''
      set -euo pipefail
      tmp=$(mktemp -d)
      export HOME="$tmp"

      # Missing argument exits 1
      if ${lib.getExe pkg} 2>/dev/null; then
        echo "Expected usage failure with no arguments" >&2
        exit 1
      fi

      # Text file preview uses bat and prints contents
      printf 'hello world\n' > "$tmp/sample.txt"
      preview=$(${lib.getExe pkg} "$tmp/sample.txt")
      [[ "$preview" == *"hello world"* ]]

      # Tilde expansion works
      preview=$(${lib.getExe pkg} "~/sample.txt")
      [[ "$preview" == *"hello world"* ]]

      # Binary file preview falls back to file(1)
      printf '\x00\x01\x02\x03\x04\x05' > "$tmp/blob.bin"
      preview=$(${lib.getExe pkg} "$tmp/blob.bin")
      [[ "$preview" == *"blob.bin"* ]]

      touch $out
    '';
  };
in
pkg
