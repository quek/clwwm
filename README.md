# clwwm

Common Lisp (SBCL) で書いた Wayland コンポジタ / ウィンドウマネージャ。
[wlroots](https://gitlab.freedesktop.org/wlroots/wlroots) 0.19 を CFFI で呼び、WM のロジックはすべて Lisp にある。
実行中に Swank (SLIME) の REPL から状態を観察・変更でき、ソースの再読み込みもコンポジタを止めずにできる。

![clwwm のデモ: フレームの分割、フォーカス移動、ウィンドウピッカー、Lisp の評価、ショートカット一覧](docs/demo.webp)

## できること

- stumpwm 風のフレーム分割 (モノクル、フローティングも)、フルスクリーン
- 浮動ウィンドウの位置と大きさを覚え、次に開いたときに同じ場所に置く (再起動しても残る)
- Mod+マウスドラッグでの移動・リサイズ、フォーカス追従、クリックでフォーカス
- キーバインド / ウィンドウルール / 起動フックを Lisp で設定 (`~/.config/clwwm/init.lisp`)
- Swank REPL (既定 `127.0.0.1:4005`)。評価はコンポジタのメインスレッド上で行われる
- プロトコル: xdg-shell、xdg-decoration (サーバ側)、xdg-toplevel-icon (受け取るだけで、まだ表示しない)、layer-shell (waybar / fuzzel / swaybg 等)、
  xdg-output、primary-selection、data-control (wl-clipboard)、wp-cursor-shape、viewporter、
  single-pixel-buffer、screencopy (grim)、xdg-foreign (v1 / v2。別プロセスのウィンドウを親にする)、ext-session-lock (Noctalia / swaylock などの画面ロック。ロッククライアントが落ちてもロックしたまま、REPL の `(force-unlock)` で解ける)、virtual keyboard / pointer (wtype / wlrctl)、DnD、
  text-input-v3 / input-method-v2 (fcitx5 などによる日本語入力。[後述](#日本語入力))
- ネスト実行 (開発用) と実機 (DRM/libinput、`Ctrl+Alt+F1..F12` で VT 切替)

## 使い方

### 開発 (ネスト実行)

```sh
nix develop            # SBCL + wlroots + 必要なライブラリ (direnv なら初回に direnv allow するだけ。nixpkgs は OS の版になる)
./run.sh               # いまの Wayland/X11 セッションの中にウィンドウとして起動
```

ネスト実行のときの Mod は **Alt** (ホストの Super と衝突しないため)。実機では **Super**。
`CLWWM_MOD=alt|logo` で上書きできる。

起動したら、別の端末から:

```sh
WAYLAND_DISPLAY=wayland-0 foot          # クライアントを繋ぐ
sbcl --script scripts/swank-eval.lisp 4005 '(with-output-to-string (*standard-output*) (windows))'
```

Emacs なら `M-x slime-connect RET localhost RET 4005`、パッケージは `clwwm`。
ソースを書き換えたら REPL で `(clwwm::reload)` (既定では `Mod+Shift+r` に設定例あり)。状態は保たれる。
読み込み元は `CLWWM_SRC` (作業ツリーの `src/`) か `clwwm::*source-dir*`。Nix でビルドした実行ファイルを使うときは必ず指定する (`./a` は設定済み)。
`ffi` `listener` `repl` `eval` `grovel` (C の関数宣言、コールバック、定数) を変えたときだけは再起動が要る。
ソースファイルを新しく足したときも、一度だけ再起動が要る (`reload` が読む一覧は `repl.lisp` にあり、起動時のものを使うため)。

### パッケージ / NixOS

```sh
nix build              # ./result/bin/clwwm (SBCL コアの実行ファイル)
nix run . -- --help
```

NixOS でセッションとして使う例:

```nix
{
  inputs.clwwm.url = "path:/home/you/dev/clwwm";   # もしくは git の URL
  # ...
  services.displayManager.sessionPackages = [ inputs.clwwm.packages.x86_64-linux.default ];
  # greetd / tuigreet などを使う場合は command = "clwwm"
}
```

## 既定のキーバインド

`Mod` = Alt (ネスト) / Super (実機)

| キー | 動作 |
|---|---|
| `Mod+r` | ターミナル (`*terminal*`、既定 ghostty)。`*terminal-app-id*` のウィンドウがすでにあれば、新しく起動せずそれにフォーカス |
| (すぐにもう一度) | ほかのアプリや空のフレームから `Mod+r` `Mod+w` `Mod+e` を続けて 2 回押す (`*double-press-seconds*`、既定 1 秒) と、押す前にいたフレームへそのウィンドウを持ってくる |
| (同じアプリが複数) | すでにそのアプリにフォーカスしているときに `Mod+r` `Mod+w` `Mod+e` を押すと、そのアプリの次のウィンドウへ回る (開いた順) |
| `Mod+w` / `Mod+e` | ブラウザ (`*browser*` 既定 Vivaldi) / エディタ (`*editor*` 既定 Emacs)。すでにあればフォーカス (`*browser-app-id*` `*editor-app-id*`) |
| `Mod+space` | アプリのランチャー。`.desktop` のアプリ (`XDG_DATA_HOME` と `XDG_DATA_DIRS` の `applications/`) を一覧にする。そのアプリのウィンドウがすでにあれば、新しく起動せずにそれにフォーカスする (一覧では「起動中」と出て、先頭に直近に使った順で並ぶ)。絞り込みと操作は `Mod+l` と同じで、名前・説明のほか英語名や実行ファイル名でも絞り込める。Shift+Enter は起動中でも新しく起動、Ctrl+Enter は起動中のウィンドウをフォーカス中のフレームへ持ってくる。ウィンドウとアプリは app-id で結びつける (`StartupWMClass`、desktop file ID、実行ファイル名。`io.github.foo.bar` は `bar.desktop` とも合う)。`defcmd` で定義した[コマンド](#コマンド)も並び、選ぶと実行する |
| `Mod+k` | ウィンドウを閉じる |
| `Mod+Shift+e` | 全ウィンドウに閉じる要求を送り、全部閉じたら終了する。保存の確認などで残っているウィンドウがあれば終了しない (30 秒待つ。`*quit-timeout*`) |
| `Mod+Ctrl+Shift+e` | 強制終了 (ウィンドウを閉じずに終わる) |
| `Mod+1` | 今のフレームだけにする (ほかのフレームのウィンドウは、このフレームの裏に回る) |
| `Mod+2` / `Mod+3` | フレームを上下 / 左右に分割する (新しい空のフレームにフォーカスが移る) |
| `Mod+4` | フレームを消す (中のウィンドウは隣のフレームの裏に回る。最後の 1 つは消せない) |
| (モノクル・全画面の間) | `Mod+o` のモノクルや `Mod+F11` の全画面の間に `Mod+1` `Mod+2` `Mod+3` `Mod+4` を押すと、それを解除するだけでフレームは操作しない (見えないところで分割されないように)。もう一度押すと操作する |
| `Mod+q` | 直前にフォーカスしていたウィンドウにフォーカス (もう一度押すと戻る。フレームの裏にいれば前面に出す) |
| `Mod+j` | 次のフレームへフォーカス (空のフレームにも移る) |
| `Mod+Tab` / `Mod+Shift+Tab` | フレームの中で、裏のウィンドウを前面に出す (次 / 前) |
| `Alt+Tab` / `Alt+Shift+Tab` | 全モニターのウィンドウを最近使った順に回す (Alt を離したところで決まる) |
| `Mod+Shift+h` / `Mod+Shift+l` | フレームを狭く / 広く |
| `Mod+Shift+j` / `Mod+Shift+k` | フレームを高く / 低く |
| `Mod+l` | ウィンドウの一覧を出して選ぶ。文字を打つと絞り込む (打った文字がこの順に名前かタイトルに現れるもの。`vv` で vivaldi)。↑↓ / Tab で選んで Enter、Esc でやめる。全モニターが対象。選んだウィンドウのフレームを前面に出す |
| `Mod+Alt+l` | 上と同じ一覧から選んで、フォーカス中のフレームへ持ってくる |
| `Mod+o` | 分割はそのままで、今のフレームのウィンドウだけを画面いっぱいにする (モノクル) / 戻す |
| `Mod+Shift+r` | ソースと設定の再読み込み |
| `Mod+f` | フルスクリーン |
| `Mod+Shift+space` | フローティング切替 |
| `Mod+,` / `Mod+.` | 前 / 次のモニターへ移る (カーソルも移る) |
| `Mod+Shift+,` / `Mod+Shift+.` | ウィンドウを前 / 次のモニターへ送る |
| `Mod+Alt+p` | 表示するモニターの切り替え: メインのみ → 両方 → サブのみ (`*main-output*` `*second-output*` `*output-mode*`) |
| `Mod+:` | Lisp の式を評価する入力欄を開く。Enter で評価して結果 (標準出力と値、エラー) を下に表示し、続けて次の式を打てる。↑↓ で履歴、Tab で関数名・変数名を補完。入力欄では ← → / Ctrl+a Ctrl+e / Alt+b Alt+f で動き、Ctrl+k Ctrl+u Ctrl+w Alt+BackSpace で消せる (Mod+l の入力欄も同じ)。Ctrl+y / Ctrl+v / Shift+Insert で貼り付け。Ctrl+c (Alt+w) か結果のクリックで、結果 (最初の値。文字列ならそのまま) をコピー。キーの長押しで繰り返す。US 配列は `Mod+Shift+;`。評価はコンポジタ本体で行うので、REPL と同じく状態を直接触れる (無限ループには注意) |
| `Print` / `Ctrl+Print` / `Alt+Print` | スクリーンショット: 範囲を選ぶ (slurp) / 選択中のモニター / フォーカス中のウィンドウ。`*screenshot-path*` に保存し、クリップボードにも入る (grim / slurp / wl-copy。Nix のパッケージは PATH に足す) |
| `Mod+Shift+/` (= `Mod+?`) | ショートカット一覧を開く / 閉じる (`bind` の第 3 引数が説明文)。入りきらなければ段組みにする |
| `Mod+左ドラッグ` / `Mod+右ドラッグ` | 移動 / リサイズ (フローティングになる)。リサイズは掴んだ位置に近い辺や角が動く |

## 設定

`~/.config/clwwm/init.lisp` (または `-c FILE` / `CLWWM_CONFIG`)。`examples/init.lisp` を参照。
パッケージ `clwwm` の中で評価されるので、主な関数と変数はそのまま使える:

- 変数: `*terminal*` `*gap*` `*border*` `*layout*`
  `*focus-follows-mouse*` `*background-color*` `*border-color-focused*` `*xkb-layout*` ...
- 関数 / マクロ: `bind` `unbind` `defcmd` `spawn` `add-rule` `arrange` `focus-window` `split-frame`
  `delete-frame` `only-frame` `resize-frame` `toggle-floating` `quit` `windows`(一覧表示)
- フック: `*startup-hooks*` (起動後) `*map-hooks*` (ウィンドウ表示時)

### コマンド

`defcmd` で定義したコマンドは、ランチャー (`Mod+space`) からアプリと同じように名前で絞り込んで実行できる。

```lisp
(defcmd neko ()
  "猫を出す / しまう"
  (toggle-neko))
```

- 先頭の文字列は説明 (省略可)。一覧に出て、絞り込みにも使われる
- 関数は定義しないので、clwwm や CL の関数と同じ名前でもよい。引数は取れない
- エラーはログに出る
- `reload` (`Mod+Shift+r`) で作り直す。`init.lisp` から消したコマンドは一覧からも消える

### 浮動ウィンドウの位置と大きさ

浮動ウィンドウを閉じると、その位置と大きさ (枠を含む外形) を app-id とタイトルの組で覚える。
同じ組のウィンドウが次に浮動で開いたら、そこに置く。クライアントが希望する大きさより、覚えた値を優先する
(Wayland ではクライアントが自分の位置を知ることも決めることもできないので、コンポジタが覚える)。

- 保存先は `$XDG_STATE_HOME/clwwm/floating-geometry.lisp` (既定 `~/.local/state/clwwm/`)。再起動しても残る
- 全画面のまま閉じた場合は、全画面にする前の外形を覚える
- 覚えた外形の中心がどのモニターにも乗らない (モニターの構成が変わったなど) ときは使わず、作業領域の中央に置く
- タイトルが毎回変わるウィンドウは、一致しないので覚えた値が使われない
- 設定: `*remember-floating-geometry*` (NIL で覚えない)、`*floating-geometry-file*` (保存先。NIL ならファイルに保存しない)、
  `*floating-geometry-limit*` (覚えておく組の数、既定 200。古いものから忘れる)

### 猫

`Mod+:` の入力欄で `(toggle-neko)` と打つと、カーソルを追いかける猫が出る (もう一度でしまう)。
X11 の [oneko](https://github.com/IreneKnapp/oneko) は xwayland-satellite の上では動けない
(ウィンドウが自分の位置を動かせず、Wayland のウィンドウの上のカーソルも見えない) ので、clwwm 自身が描く。

- 起動時から出すには、`init.lisp` に `(push 'show-neko *startup-hooks*)`
- クリックは猫を素通りして、下のウィンドウに届く。全画面のウィンドウの上にも出る
- 寝ている間は何も描き直さない (タイマーも止まる)
- 設定: `*neko-speed*` `*neko-interval*` `*neko-idle*` `*neko-scale*` `*neko-line-color*` `*neko-fur-color*`

猫の絵と動きは oneko によるものです (原作 xneko: Masayuki Koba 氏、oneko: Tatsuya Kato 氏、1.2.6: Irene Knapp 氏)。
oneko は README で PDS (パブリックドメイン) とされています。

## 日本語入力

fcitx5 (+ fcitx5-mozc など) を使う。コンポジタは text-input-v3 (アプリ側) と input-method-v2 (IME 側) を中継し、
IME が取ったキーボードグラブにキーを流し、候補窓を入力位置の下に出す。

1. NixOS なら `i18n.inputMethod = { enable = true; type = "fcitx5"; fcitx5.waylandFrontend = true; fcitx5.addons = [ pkgs.fcitx5-mozc ]; };`
2. 起動時に fcitx5 を立ち上げる。`init.lisp` に `(push (lambda () (spawn "fcitx5 -d -r")) *startup-hooks*)`
   (別セッションで fcitx5 が動いていると、新しい fcitx5 は起動できず、そのセッションの Wayland に繋がったままになる。`-r` で置き換える)
3. アプリ側は text-input-v3 を使うもの (foot、Firefox、GTK4 など) がそのまま動く。
   GTK3 / Qt は `GTK_IM_MODULE=wayland` / `QT_IM_MODULE=wayland` (または `fcitx`) を設定する。

Mod を使うキーバインドはコンポジタが先に処理するので、IME のトリガーキーに Mod 付きの組み合わせは使えない。
(ネスト実行の Mod は Alt なので、Alt 系のトリガーは使えない)

## 構成

| ファイル | 内容 |
|---|---|
| `src/grovel-constants.txt` → `src/grovel.lisp` | C 構造体のオフセット/enum。`scripts/regen-grovel.sh` で再生成 |
| `src/ffi.lisp` | libwayland / wlroots / xkbcommon の CFFI 宣言 |
| `src/listener.lisp` | `wl_listener` を Lisp クロージャに結びつける (`container_of` 不要) |
| `src/wm.lisp` | 状態、フレーム (分割の木)、配置、フォーカス、キーバインド |
| `src/screenshot.lisp` | `Print` のスクリーンショット (grim / slurp / wl-copy を呼ぶ) |
| `src/ui.lisp` | clwwm 自身が描く画面の土台 (Pango/Cairo で描いて wlr_buffer にする、入力を受け取る画面、1 行の入力欄) |
| `src/picker.lisp` | `Mod+l` のウィンドウ選択 |
| `src/launcher.lisp` | `Mod+space` のランチャー (`.desktop` のアプリ。起動中ならフォーカス) と `defcmd` のコマンド |
| `src/help.lisp` | `Mod+Shift+/` のショートカット一覧 |
| `src/prompt.lisp` | `Mod+:` の式の入力欄と評価 |
| `src/neko.lisp` / `src/neko-sprites.lisp` | カーソルを追いかける猫と、その絵 (oneko のもの) |
| `src/ime.lisp` | text-input-v3 ⇄ input-method-v2 の中継、IME のキーボードグラブ、候補窓 |
| `src/input.lisp` | seat、キーボード、ポインタ、マウスグラブ、DnD |
| `src/layer.lisp` | layer-shell、ポップアップ |
| `src/server.lisp` | 出力、xdg-shell、装飾、起動 `main` |
| `src/repl.lisp` | Swank (メインスレッドで評価)、設定ファイル、`reload` |
| `src/toplevel.lisp` | 実行ファイルのエントリポイントと CLI |

### 設計メモ

- 状態は特殊変数 (`*windows*` `*focused*` `*selmon*` …)。REPL から直接見て、直接直せる。
- Swank は `:fd-handler` 方式。wl のイベントループ上の 10ms タイマから `serve-event` を回すので、
  REPL からの評価が Wayland と同じスレッドで走り、wlroots を安全に呼べる。
- C のコールバックは `dispatch-listener` ひとつだけ。listener のアドレスから Lisp のクロージャを引く。
- wlroots の enum は grovel で取る (0.19 では `WLR_SCENE_NODE_ROOT` がなく値がずれるなど、手書きは危ない)。

## トラブルシューティング

- 実機で画面が出ないとき: `CLWWM_DEBUG=1 clwwm 2>&1 | tee /tmp/clwwm.log` で wlroots のデバッグログを取る。
  出力の追加 / 削除は `clwwm: output NAME added|removed` として通常ログにも出る。
- NVIDIA (プロプライエタリ) で表示が乱れる場合は、wlroots の環境変数
  `WLR_NO_HARDWARE_CURSORS=1` / `WLR_DRM_NO_ATOMIC=1` / `WLR_DRM_NO_MODIFIERS=1` を試す。
- NVIDIA でゲームなどの全画面が真っ黒になるときは、`init.lisp` に `(setf *direct-scanout* nil)` (直接スキャンアウトを使わない。起動時だけ効く)。
  Wine / Proton のゲームのマウス視点 (相対ポインタ・ポインタ拘束) には対応している。
- Wine / Proton のゲームを `Mod+F11` で全画面にしても、枠とタイトルバーの分だけ小さく描かれるとき: X11 のウィンドウは、
  全画面にする前に 1px だけ縮めて、余白を計算し直させている。直らないときは、`Mod+F11` で解除してもう一度押す。
  縮めたくなければ `(setf *fullscreen-nudge-ms* nil)`。

## 既知の制限

- `*layout*` (タイル / モノクル) は全モニター共通。モニターごとに持つのは、フレームの木と layer surface (バーなど) の領域。
- GPU を使うクライアントは wlroots (GLES2 / dmabuf) 任せ。Vulkan レンダラは未検証。
- 実機 (DRM) バックエンドは未テスト。開発はネスト実行で行っている。
- ログ: `(set-log-level :debug)` (`:silent` `:error` `:info` `:debug`) で wlroots のログの詳しさを実行中に変えられる。`(log-to-file "/path")` でログの出力先も切り替えられる。
  init.lisp の `*log-level*` `*log-file*` で起動時から指定できる。ログイン画面から起動したときの設定例は `examples/init.lisp`。
- カーソル: `init.lisp` に `(setf *cursor-theme* "Bibata-Modern-Ice" *cursor-size* 24)`。省略時は `XCURSOR_THEME` `XCURSOR_SIZE`、サイズが無ければ 24。実行中は `(set-cursor-theme "Bibata-Modern-Ice" 32)` で変えられる (起動済みのアプリには反映されず、新しく起動するものから)。テーマは `XCURSOR_PATH` などから探すので、インストールしておく。
- フレーム: モニターごとに、画面を分割したフレームの木を持つ (stumpwm と同じ)。ウィンドウはフォーカス中のフレームの前面に出て、同じフレームのウィンドウは裏に重なる。分割したばかりのフレームは空で、枠線だけが出る。浮動ウィンドウとダイアログはフレームの外。ワークスペースは廃止した (`add-rule` の `:workspace` は無視される)。
- XWayland 未対応。X11 アプリは `xwayland-satellite` を別に起動して `DISPLAY` を設定すれば動く (`examples/init.lisp` 参照)。
- Swank は 127.0.0.1 に認証なしで待ち受ける。マルチユーザ環境では `--no-swank` を使うこと。
- virtual-keyboard / screencopy / data-control / input-method は任意のクライアントに公開している (ロックダウンなし)。
  input-method を悪意あるクライアントが取ると、キー入力を横取りできる。
- 日本語入力は fcitx5 + mozc で、未確定文字列・候補窓・変換・確定までネスト実行で確認した。
  実機のキーボードでのトリガーキー (全角/半角 など) と、GTK / Qt アプリでの確認は未了。

## テスト

ネスト実行したコンポジタに、wtype / wlrctl / grim で外から入力を与え、Swank で状態を確認する:

```sh
nix shell nixpkgs#foot nixpkgs#grim nixpkgs#wtype nixpkgs#wlrctl -c ./run.sh &
WAYLAND_DISPLAY=wayland-0 wtype -M alt -k r -m alt                 # Mod+r (ターミナル)
WAYLAND_DISPLAY=wayland-0 grim shot.png                          # 画面を撮る
```
