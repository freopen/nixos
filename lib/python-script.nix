{
  formats,
  lib,
  python3,
  runCommand,
  writers,
}:
{
  name,
  src,
  pythonPackages ? _: [ ],
  runtimeInputs ? [ ],
  settings ? null,
  validateSettings ? (settings != null),
  integrationTest ? null,
}:
let
  jsonFormat = formats.json { };
  settingsEnvVar = "${lib.toUpper (lib.replaceStrings [ "-" "." ] [ "_" "_" ] name)}_SETTINGS";
  settingsFile =
    if settings == null then null else jsonFormat.generate "${name}-settings.json" settings;

  wrapperArgs =
    lib.optionals (runtimeInputs != [ ]) [
      "--prefix"
      "PATH"
      ":"
      (lib.makeBinPath runtimeInputs)
    ]
    ++ lib.optionals (settingsFile != null) [
      "--set-default"
      settingsEnvVar
      "${settingsFile}"
    ];

  basePkg = writers.writePython3Bin name {
    doCheck = false;
    libraries = pythonPackages python3.pkgs;
    makeWrapperArgs = wrapperArgs;
  } src;

  settingsCheck =
    if !validateSettings then
      null
    else if settingsFile == null then
      throw "mkPythonApp (${name}): validateSettings requires settings != null"
    else
      runCommand "validate-${name}-settings"
        {
          nativeBuildInputs = [ (python3.withPackages pythonPackages) ];
          ${settingsEnvVar} = "${settingsFile}";
        }
        ''
          python3 - ${lib.escapeShellArg "${src}"} <<'EOF'
          import importlib.util
          import sys
          from pathlib import Path

          src_path = Path(sys.argv[1])
          spec = importlib.util.spec_from_file_location("_nix_script", src_path)
          assert spec is not None and spec.loader is not None
          mod = importlib.util.module_from_spec(spec)
          sys.modules[spec.name] = mod
          spec.loader.exec_module(mod)
          mod.Settings.load()
          EOF
          touch $out
        '';

  integrationCheck =
    if integrationTest == null then
      null
    else
      let
        testName = if (integrationTest.name or null) != null then integrationTest.name else "test-${name}";
        testEnv = integrationTest.env or (_: { });
        extraInputs = integrationTest.nativeBuildInputs or [ ];
        testDir = builtins.dirOf integrationTest.testFile;
      in
      runCommand testName
        (
          {
            PYTHONPATH = "${testDir}";
            nativeBuildInputs = [
              (python3.withPackages (ps: [ ps.pytest ] ++ pythonPackages ps))
            ]
            ++ extraInputs;
          }
          // testEnv basePkg
        )
        ''
          pytest -p no:cacheprovider -c ${../pyproject.toml} -m integration ${integrationTest.testFile}
          touch $out
        '';

  testsAttrs =
    lib.optionalAttrs (settingsCheck != null) {
      settings = settingsCheck;
    }
    // lib.optionalAttrs (integrationCheck != null) {
      integration = integrationCheck;
    };
in
basePkg.overrideAttrs (old: {
  passthru =
    (old.passthru or { })
    // lib.optionalAttrs (settingsFile != null) {
      inherit settingsEnvVar settingsFile;
    }
    // lib.optionalAttrs (testsAttrs != { }) {
      tests = (old.passthru.tests or { }) // testsAttrs;
    };
})
