{
  lib,
  rustPlatform,
  fetchNpmDeps,
  cargo-tauri,
  nodejs,
  npmHooks,
  pkg-config,
  wrapGAppsHook3,
  jq,
  cmake,
  perl,
  aws-lc,
  dbus,
  glib-networking,
  libayatana-appindicator,
  openssl,
  webkitgtk_4_1,
  cacert,
  procps,
  src,
  version,
}:
rustPlatform.buildRustPackage (finalAttrs: {
  pname = "lumo-desktop";
  inherit src version;

  inherit (import ./lock.nix) cargoHash;
  npmDeps = fetchNpmDeps {
    inherit (finalAttrs) src;
    name = "${finalAttrs.pname}-${finalAttrs.version}-npm-deps";
    hash = (import ./lock.nix).npmDepsHash;
  };

  cargoRoot = "src-tauri";
  buildAndTestSubdir = finalAttrs.cargoRoot;

  # The Tauri updater installs releases over the running app, which a store path refuses; when Proton marks this
  # version unsupported it would hide every window until that install succeeds. Without endpoints the startup check
  # fails, which upstream logs and ignores.
  postPatch = ''
    jq 'del(.plugins.updater.endpoints)' src-tauri/tauri.conf.json > tauri.conf.json.new
    mv tauri.conf.json.new src-tauri/tauri.conf.json
  '';

  nativeBuildInputs = [
    cargo-tauri.hook
    nodejs
    npmHooks.npmConfigHook
    pkg-config
    wrapGAppsHook3
    jq
    # aws-lc-sys, under rustls and lettre.
    cmake
    perl
  ];

  buildInputs = [
    # rustls's crypto: nixpkgs' cargo setup hook sets `AWS_LC_SYS_USE_SYSTEM`, so aws-lc-sys links this one.
    aws-lc
    # The keyring's Secret Service backend.
    dbus
    glib-networking
    # The tray icon; the bundler requires it, and the app loads it with dlopen.
    libayatana-appindicator
    openssl
    webkitgtk_4_1
  ];

  nativeCheckInputs = [
    # The Luminance connector builds its HTTPS client, which loads the CA roots, when constructed.
    cacert
    # The shell connector's timeout test checks with `ps` that the shell and its child are gone.
    procps
  ];

  preFixup = ''
    gappsWrapperArgs+=(--prefix LD_LIBRARY_PATH : ${lib.makeLibraryPath [libayatana-appindicator]})
  '';

  meta = {
    description = "Proton's Lumo assistant as a desktop app, with connectors, schedules and skills";
    homepage = "https://github.com/ProtonLumo/lumo-desktop";
    license = lib.licenses.gpl3Only;
    mainProgram = "lumo-desktop";
    platforms = lib.platforms.linux;
  };
})
