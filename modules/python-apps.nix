{
  config,
  lib,
  pkgs,
  ...
}:
let
  helpers = import ../lib { inherit pkgs; };
  jsonFormat = pkgs.formats.json { };
  cfg = config.local.pythonApps;

  integrationTestSubmodule = lib.types.submodule {
    options = {
      name = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Optional derivation name for the integration test check.";
      };
      testFile = lib.mkOption {
        type = lib.types.path;
        description = "Path to the pytest file containing @pytest.mark.integration tests.";
      };
      nativeBuildInputs = lib.mkOption {
        type = lib.types.listOf lib.types.package;
        default = [ ];
        description = "Additional packages required during the integration test.";
      };
      env = lib.mkOption {
        type = lib.types.functionTo (lib.types.attrsOf lib.types.str);
        default = _: { };
        description = "Function receiving the built package and returning extra test environment variables.";
      };
      nativeOnly = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Only register the integration test when hostPlatform == buildPlatform.";
      };
    };
  };

  pythonAppSubmodule = lib.types.submodule (
    { name, config, ... }:
    {
      options = {
        src = lib.mkOption {
          type = lib.types.path;
          description = "Path to the Python script entrypoint.";
        };
        pythonPackages = lib.mkOption {
          type = lib.types.functionTo (lib.types.listOf lib.types.package);
          default = _: [ ];
          description = "Selector function returning Python packages required at runtime and in tests.";
        };
        runtimeInputs = lib.mkOption {
          type = lib.types.listOf lib.types.package;
          default = [ ];
          description = "Packages prepended to PATH for the wrapped Python executable.";
        };
        settings = lib.mkOption {
          type = lib.types.nullOr jsonFormat.type;
          default = null;
          description = "Free-form JSON-serializable Nix settings exposed to the script via <APP_NAME>_SETTINGS.";
        };
        validateSettings = lib.mkOption {
          type = lib.types.bool;
          default = config.settings != null;
          description = "Validate the generated settings JSON against the script's Settings Pydantic model in system.checks.";
        };
        integrationTest = lib.mkOption {
          type = lib.types.nullOr integrationTestSubmodule;
          default = null;
          description = "Integration test automatically registered in system.checks.";
        };
        package = lib.mkOption {
          type = lib.types.package;
          readOnly = true;
          description = "The built, wrapped Python executable derivation.";
        };
        exe = lib.mkOption {
          type = lib.types.str;
          readOnly = true;
          description = "Store path to the wrapped Python executable binary.";
        };
      };

      config = {
        package = helpers.mkPythonApp {
          inherit name;
          inherit (config)
            src
            pythonPackages
            runtimeInputs
            settings
            validateSettings
            integrationTest
            ;
        };
        exe = lib.getExe config.package;
      };
    }
  );
in
{
  options.local.pythonApps = lib.mkOption {
    type = lib.types.attrsOf pythonAppSubmodule;
    default = { };
    description = "Local Python applications whose integration tests are automatically registered in system.checks.";
  };

  config = lib.mkIf (cfg != { }) {
    system.checks = lib.concatLists (
      lib.mapAttrsToList (
        _: app:
        lib.optional ((app.package.tests or { }) ? settings) app.package.tests.settings
        ++ lib.optional (
          app.integrationTest != null
          && (!app.integrationTest.nativeOnly || pkgs.stdenv.hostPlatform == pkgs.stdenv.buildPlatform)
        ) app.package.tests.integration
      ) cfg
    );
  };
}
