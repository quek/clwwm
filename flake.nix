{
  description = "clwwm - a Wayland compositor / window manager in Common Lisp (wlroots via CFFI)";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs = { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      lib = pkgs.lib;
      lisp = pkgs.sbcl.withPackages (ps: with ps; [
        cffi cffi-grovel alexandria swank fiveam cl-ppcre
      ]);
      cLibs = with pkgs; [
        wlroots_0_19 wayland libxkbcommon pixman libinput libdrm mesa libGL
        # ui.lisp (clwwm 自身が描く画面: ウィンドウ選択など) の文字描画
        cairo pango glib
      ];
      buildTools = with pkgs; [
        lisp pkg-config gcc wayland-scanner wayland-protocols wlr-protocols
      ];
      cursorPath = "${pkgs.bibata-cursors}/share/icons";
      cursorTheme = "Bibata-Modern-Ice";
    in {
      # nix build / nix run : 実行ファイル (SBCL コアを save-lisp-and-die したもの)
      packages.${system}.default = pkgs.stdenv.mkDerivation {
        pname = "clwwm";
        version = "0.1.0";
        src = self;
        nativeBuildInputs = buildTools ++ [ pkgs.makeWrapper ];
        buildInputs = cLibs;
        dontConfigure = true;
        # strip すると SBCL のコアが壊れる
        dontStrip = true;
        dontPatchELF = true;

        buildPhase = ''
          runHook preBuild
          export HOME=$TMPDIR
          export XDG_CACHE_HOME=$TMPDIR/cache
          export LD_LIBRARY_PATH=${lib.makeLibraryPath cLibs}
          sbcl --noinform --non-interactive \
            --eval '(require :asdf)' \
            --eval '(asdf:load-asd (truename "clwwm.asd"))' \
            --eval '(asdf:load-system :clwwm)' \
            --eval '(sb-ext:save-lisp-and-die "clwwm-core" :executable t :toplevel (function clwwm::toplevel) :save-runtime-options t)'
          runHook postBuild
        '';

        installPhase = ''
          runHook preInstall
          install -Dm755 clwwm-core $out/libexec/clwwm/clwwm-core
          makeWrapper $out/libexec/clwwm/clwwm-core $out/bin/clwwm \
            --prefix LD_LIBRARY_PATH : ${lib.makeLibraryPath cLibs} \
            --suffix PATH : ${lib.makeBinPath [ pkgs.grim pkgs.slurp pkgs.wl-clipboard ]} \
            --set-default XCURSOR_PATH ${cursorPath} \
            --set-default XCURSOR_THEME ${cursorTheme}
          install -Dm644 data/clwwm.desktop $out/share/wayland-sessions/clwwm.desktop
          runHook postInstall
        '';

        # services.displayManager.sessionPackages = [ clwwm ] 用
        passthru.providedSessions = [ "clwwm" ];
        meta.mainProgram = "clwwm";
      };

      apps.${system}.default = {
        type = "app";
        program = "${self.packages.${system}.default}/bin/clwwm";
      };

      # nix develop : 開発シェル (./run.sh で起動、Swank で実行時に再読み込み)
      devShells.${system}.default = pkgs.mkShell {
        nativeBuildInputs = buildTools;
        buildInputs = cLibs;
        # CFFI は dlopen で探すので、ライブラリのパスを渡す
        LD_LIBRARY_PATH = lib.makeLibraryPath cLibs;
        XCURSOR_PATH = cursorPath;
        XCURSOR_THEME = cursorTheme;
      };
    };
}
