{
  description = "straps-classifier — tool-call risk classification with guard vetoes before confirmation in every scope";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    straps.url = "git+https://github.com/ducharmemp/straps";
    straps.inputs.nixpkgs.follows = "nixpkgs";
    neovim-nightly-overlay.url = "github:nix-community/neovim-nightly-overlay";
  };

  outputs = { self, nixpkgs, straps, ... }@inputs:
    let
      systems = [ "x86_64-linux" "aarch64-linux" "x86_64-darwin" "aarch64-darwin" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      nightlyPackages = system: inputs.neovim-nightly-overlay.inputs.nixpkgs.legacyPackages.${system}.extend (_: _: {
        neovim-unwrapped = inputs.neovim-nightly-overlay.packages.${system}.default;
      });

      mkClassifier = pkgs: pkgs.vimUtils.buildVimPlugin {
        pname = "straps-classifier";
        version = self.shortRev or self.dirtyShortRev or "dev";
        src = self;
        # curl is the only required runtime program (fn.typesafe and fn.classifier_* shell out to it); best-effort mode also runs jj and git in a project that has them.
        # Not wrapped in: surface it through the nixvim module's extraPackages,
        # which straps already does for its own provider.
        meta = {
          description = "Risk classifier for straps.nvim tool calls, backed by TypeSafe's System One API, Anthropic or OpenAI";
          license = nixpkgs.lib.licenses.mit;
        };
      };

      mkTrynix = pkgs: pkgs.wrapNeovimUnstable pkgs.neovim-unwrapped {
        plugins = [ straps.packages.${pkgs.stdenv.hostPlatform.system}.default (mkClassifier pkgs) ];
        waylandSupport = false;
        luaRcContent = ''require("straps").setup({}) require("straps_classifier").setup({ models = { typesafe = "jev-latest" } })'';
        wrapperArgs = [ "--prefix" "PATH" ":" (nixpkgs.lib.makeBinPath [ pkgs.curl pkgs.ripgrep ]) ];
      };
    in
    {
      packages = forAllSystems (pkgs: rec {
        straps-classifier = mkClassifier pkgs;
        trynix = mkTrynix pkgs;
        default = straps-classifier;
      } // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        session-sandbox = import ./session-sandbox.nix { inherit pkgs; src = ./.; straps = straps.outPath; };
      });

      overlays.default = final: prev: {
        vimPlugins = prev.vimPlugins // { straps-classifier = mkClassifier final; };
      };

      # Import into a nixvim configuration ALONGSIDE the straps module:
      #   imports = [
      #     straps.nixvimModules.default
      #     straps-classifier.nixvimModules.default
      #   ];
      #   plugins.straps.enable = true;
      #   plugins.straps-classifier.enable = true;
      #
      # The classifier's setup() must run while the guard chain is still
      # unfrozen — straps freezes it when the first session opens — and after
      # straps' own setup() has registered hook.confirm, which this plugin
      # chains. Both are satisfied by emitting our extraConfigLua with
      # lib.mkAfter: nixvim concatenates the blocks, straps' setup lands first,
      # and no session can exist at startup.
      nixvimModules = rec {
        straps-classifier = { lib, config, pkgs, ... }:
          let
            cfg = config.plugins.straps-classifier;
          in
          {
            options.plugins.straps-classifier = {
              enable = lib.mkEnableOption "straps-classifier, the tool-call risk classifier";
              package = lib.mkOption {
                type = lib.types.package;
                default = mkClassifier pkgs;
                defaultText = lib.literalExpression ''straps-classifier.packages.''${system}.default'';
                description = "The straps-classifier plugin package.";
              };
              settings = lib.mkOption {
                type = with lib.types; attrsOf anything;
                default = { };
                example = {
                  models.typesafe = "YOUR_TYPESAFE_MODEL";
                  deny_threshold = 0.9;
                  always_deny_patterns = [ "rm%s+%-rf%s+/" "%.ssh/id_" ];
                };
                description = ''
                  Passed verbatim to require("straps_classifier").setup(). See
                  :help straps-classifier-options for every key.

                  Set `models` for each adapter you use. With this plugin enabled
                  and no model or no credential reachable for the selected adapter
                  (TypeSafe by default), calls that require assessment are denied. Stock delegation
                  tools skip this assessment.
                '';
              };
            };
            config = lib.mkIf cfg.enable {
              extraPlugins = [ cfg.package ];
              extraPackages = [ pkgs.curl ];
              extraConfigLua = lib.mkAfter ''
                require("straps_classifier").setup(${lib.generators.toLua { } cfg.settings})
              '';
            };
          };
        default = straps-classifier;
      };

      checks = nixpkgs.lib.genAttrs systems (system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          mkTests = pkgs: pkgs.stdenvNoCC.mkDerivation {
            name = "straps-classifier-tests";
            src = self;
            nativeBuildInputs = [
              pkgs.neovim pkgs.git pkgs.jujutsu pkgs.coreutils
              pkgs.luajitPackages.busted pkgs.luajitPackages.nlua
            ];
            dontBuild = true;
            doCheck = true;
            checkPhase = ''
              ${if pkgs.stdenv.hostPlatform.isLinux then "CLASSIFIER_TEST_NO_NETWORK=1" else "CLASSIFIER_TEST_UNSANDBOXED=1"} STRAPS_ROOT=${straps} bash tests/run.sh
            '';
            installPhase = "touch $out";
          };
        in
        {
          tests = mkTests pkgs;
        }
        // nixpkgs.lib.optionalAttrs (inputs.neovim-nightly-overlay.packages ? ${system}) {
          tests-nightly = mkTests (nightlyPackages system);
        });

      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          packages = [
            pkgs.neovim pkgs.curl pkgs.bubblewrap pkgs.bash pkgs.coreutils pkgs.git pkgs.jujutsu
            pkgs.luajitPackages.busted pkgs.luajitPackages.nlua
          ] ++ pkgs.lib.optionals pkgs.stdenv.hostPlatform.isLinux [ pkgs.systemd ];
          shellHook = ''
            export STRAPS_ROOT=''${STRAPS_ROOT:-${straps}}
          '';
        };
      });
    };
}
