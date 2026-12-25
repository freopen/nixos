{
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
  integrationTest ? null,
}:
let
  basePkg = writers.writePython3Bin name {
    doCheck = false;
    libraries = pythonPackages python3.pkgs;
    makeWrapperArgs = lib.optionals (runtimeInputs != [ ]) [
      "--prefix"
      "PATH"
      ":"
      (lib.makeBinPath runtimeInputs)
    ];
  } src;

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
in
basePkg.overrideAttrs (old: {
  passthru =
    (old.passthru or { })
    // lib.optionalAttrs (integrationCheck != null) {
      tests.integration = integrationCheck;
    };
})
