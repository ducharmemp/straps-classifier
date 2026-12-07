{ pkgs, src, straps }:
let
  nvim = pkgs.neovim-unwrapped;
  python = pkgs.python3;
  bwrap = pkgs.bubblewrap;
  shell = pkgs.bash;
  core = pkgs.coreutils;
  seccomp = pkgs.lib.getLib pkgs.libseccomp;
  closure = pkgs.closureInfo { rootPaths = [ nvim python bwrap shell core seccomp ]; };
  classifierFiles = pkgs.lib.fileset.toSource {
    root = src;
    fileset = pkgs.lib.fileset.unions [ (src + "/lua/straps_classifier") (src + "/plugin/straps_classifier.lua") ];
  };
  strapsFiles = pkgs.runCommand "pinned-straps-runtime" { } ''
    mkdir -p "$out"
    cp -R ${straps}/lua ${straps}/plugin "$out/"
    test -z "$(find "$out" ! -type d ! -type f -print -quit)"
  '';
  launcher = pkgs.writeText "session-sandbox-launcher.py" (builtins.replaceStrings
    [ "@python@" "@bwrap@" "@nvim@" "@shell@" "@core@" "@closure@" "@seccomp@" "@systemd@" ]
    [ "${python}/bin/python3" "${bwrap}/bin/bwrap" "${nvim}/bin/nvim" "${shell}/bin/bash" "${core}/bin" "${closure}/store-paths"
      "${seccomp}/lib/libseccomp.so.2" "${pkgs.lib.getBin pkgs.systemd}/bin" ]
    (builtins.readFile (src + "/tests/session/launcher.py")));
in
pkgs.runCommand "session-sandbox" { } ''
  mkdir -p "$out/bin" "$out/runtime/runner" "$out/libexec"
  ln -s ${classifierFiles} "$out/runtime/classifier"
  ln -s ${strapsFiles} "$out/runtime/straps"
  ln -s ${launcher} "$out/libexec/launcher.py"
  for name in session cases write_cases edit_cases delete_cases read_pairs write_pairs edit_pairs delete_pairs move_pairs; do
    file="${src}/tests/session/$name.lua"
    test -f "$file" && test ! -L "$file" || exit 1
    cp "$file" "$out/runtime/runner/$name.lua"
  done
  printf '%s\n' '#!${shell}/bin/bash -p' "exec ${python}/bin/python3 -I ${launcher} launch $out \"\$@\"" > "$out/bin/session-sandbox"
  chmod 0555 "$out/bin/session-sandbox"
''
