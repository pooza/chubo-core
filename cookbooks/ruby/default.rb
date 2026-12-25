# rbenv でビルドする Ruby。⚠⚠ **宣言が無ければ何もしないのが正しい振る舞い。**
# 以前は `ruby.version` を見ており、**書かないノードには platform 既定の `3.4` が降ってきて**、
# 「system ruby のままにしたい」という意図と逆に **本番 shallu の Mastodon の Ruby を
# 入れ替える**ところだった（pooza/chubo2#71）。`ruby.rbenv.version` は rbenv 専用なので、
# 書いていない ＝ system ruby のまま、が初めて成立する。
exit unless node.dig('ruby', 'rbenv', 'version')

deployer = node.dig('deployer', 'user')
home = "/home/#{deployer}"
version = node.dig('ruby', 'rbenv', 'version').to_s
global = (node.dig('ruby', 'rbenv', 'global') || version).to_s

# YJIT を有効化するため Rust を先に用意してから rbenv でビルドする。
# rbenv install は not_if で「YJIT 有効なら実行しない」＝ YJIT 無効ビルドは --force で作り直す。
# itamae の execute は environment 属性を持たないため、環境変数はコマンド文字列に前置する。
case node.platform
when 'freebsd'
  # rbenv / ruby-build / ビルド依存（rust 含む）はすべて pkg で入る
  # ⚠ ports の openssl は入れない（下の configure_opts のコメント参照）
  # ruby（pkg）はビルド時のベース Ruby（下の env のコメント参照）
  ['rbenv', 'ruby-build', 'autoconf', 'bison', 'readline',
    'libyaml', 'libffi', 'rust', 'ruby'].each do |pkg|
    package pkg
  end

  rbenv = 'rbenv'

  # --with-openssl-dir=/usr: base の OpenSSL に固定する。指定しないと ruby-build は
  #   `/usr/local/include/openssl` があれば ports の openssl を選ぶ。ports の openssl は
  #   既定の版が切り替わると共有ライブラリの名前が変わり（3.0 → 3.5 で libssl.so.12 →
  #   .so.17）、`pkg upgrade` 1 回で Ruby 本体と openssl をリンクした拡張（puma など）が
  #   すべて LoadError で起動しなくなる（pooza/chubo2 で本番が止まった）。base の
  #   OpenSSL は OS のメジャー版の間は名前が変わらず、修正は freebsd-update で入る。
  #   CA バンドルも base の /etc/ssl/cert.pem を見るので、ports 版の cert.pem の手当ても要らない。
  # ⚠ ports の openssl が入っていると、/usr を指定しても -I/-L /usr/local（libyaml 等）経由で
  #   ports 側を掴みうる。作り直しても直らないので、ビルドの前に落として気づけるようにする。
  # --with-baseruby: ビルド中の bundled gems の取得はベース Ruby で走り、既定では PATH の
  #   ruby（＝rbenv の global）が使われる。それが上の理由で壊れていると net/https が読めずに
  #   ビルドが止まる（作り直したい Ruby が、作り直しの邪魔をする）。RBENV_VERSION=system では
  #   避けられなかった。pkg の ruby は base の OpenSSL にリンクしているので壊れない。
  # --disable-dtrace: FreeBSD 15.2 の lld は、dtrace -G が作る probes.o（.note.GNU-stack が無い）を
  #   「実行可能スタックが要る」として拒み、miniruby のリンクで止まる（Ruby 4.1.0 で 3 台とも再現・
  #   pooza/chubo2#338）。DTrace のプローブは使っていないので外す。
  configure_opts = '--with-openssl-dir=/usr --with-baseruby=/usr/local/bin/ruby --disable-dtrace'
  env = "RUBY_CONFIGURE_OPTS='#{configure_opts}' "

  # 標準添付の openssl 拡張が base の libssl にリンクしているか。
  # 名前の変わった ports の libssl を指している（＝起動できない）Ruby もここで作り直しになる。
  # ⚠ 作り直しても、gem の拡張（puma / eventmachine / hiredis-client など）は古いリンクのまま。
  #   版ごとの `gem pristine --all` と、vendor/bundle を持つアプリの入れ直しを手で流す（レシピではやらない）。
  #   ⚠ vendor/bundle に openssl gem があると bundler 自身がそれを読んで落ちるので、
  #   `bundle pristine` の前にその gem だけ消して `bundle install` する。
  ruby_archdir = "RBENV_VERSION=#{version} #{rbenv} exec ruby -e 'print RbConfig::CONFIG[\"archdir\"]'"
  build_opts_check = %(ldd "$(#{ruby_archdir})/openssl.so" | grep -q ' /usr/lib/libssl\\.')

  # 既存ノードは手で移す: `pkg delete openssl` → 版ごとに `rbenv install --force` → `gem pristine --all`
  execute 'verify ports openssl is not installed (pkg delete openssl)' do
    command '! pkg info -e openssl'
  end
when 'ubuntu'
  # apt に rbenv / ruby-build / rust が無いため git + rustup で用意する
  ['git', 'curl', 'build-essential', 'autoconf', 'bison', 'libssl-dev',
    'libreadline-dev', 'zlib1g-dev', 'libyaml-dev', 'libffi-dev',
    'libgdbm-dev', 'libncurses-dev', 'pkg-config', 'libjemalloc-dev'].each do |pkg|
    package pkg
  end

  rbenv_root = "#{home}/.rbenv"
  cargo_home = "#{home}/.cargo"
  rbenv = "#{rbenv_root}/bin/rbenv"

  # ビルドオプションは明示する。itamae は pooza の login shell 経由で sudo するため、
  # 指定しないと zshenv の RUBY_CONFIGURE_OPTS が漏れ込み、何が効いているか読めない。
  #
  # --with-jemalloc: 意図した設定。Ruby 本体が jemalloc をリンクしていないと、
  #   jemalloc をリンクした拡張（vendor/bundle の .so）を dlopen した時に
  #   `cannot allocate memory in static TLS block` で落ちる。
  # --with-openssl-dir=/usr: system OpenSSL に固定する。これが無いと ruby-build が
  #   「system openssl が定義の上限より新しい」と判断して OpenSSL を Ruby の prefix へ
  #   同梱ビルドしてしまい、同梱の古い libssl が先にロードされる。その状態で system の
  #   共有ライブラリ（libvips → libcurl）を dlopen すると
  #   `version OPENSSL_3.2.0 not found` で失敗する。
  configure_opts = '--with-jemalloc --with-openssl-dir=/usr'
  env = "RBENV_ROOT=#{rbenv_root} RUBY_CONFIGURE_OPTS='#{configure_opts}'" \
    " PATH=#{rbenv_root}/bin:#{rbenv_root}/shims:#{cargo_home}/bin:/usr/local/bin:/usr/bin:/bin "

  # 既存の Ruby が上の 2 点を満たしているか。満たしていなければ作り直す。
  # `rbenv install --force` は prefix を消さないので、同梱 openssl ディレクトリの
  # 有無ではなく「実際に何をリンクしているか」で判定する。
  ruby_openssl = "#{env}RBENV_VERSION=#{version} #{rbenv} exec" \
    " ruby -ropenssl -e 'print OpenSSL::OPENSSL_LIBRARY_VERSION.split[1]'"
  build_opts_check = %(test "$(#{ruby_openssl})" = "$(openssl version | awk '{print $2}')")
  # jemalloc は LIBS ではなく MAINLIBS に載る（LIBS を見ると毎回リビルドになる）
  jemalloc_expr = %(exit RbConfig::CONFIG["MAINLIBS"].to_s.include?("-ljemalloc"))
  build_opts_check +=
    " && #{env}RBENV_VERSION=#{version} #{rbenv} exec ruby -e '#{jemalloc_expr}'"

  git rbenv_root do
    repository 'https://github.com/rbenv/rbenv.git'
    user deployer
  end

  git "#{rbenv_root}/plugins/ruby-build" do
    repository 'https://github.com/rbenv/ruby-build.git'
    user deployer
  end

  # Rust（rustup / 最小プロファイル）。YJIT のビルドに必要
  execute "install rustup for #{deployer}" do
    command "HOME=#{home} CARGO_HOME=#{cargo_home} RUSTUP_HOME=#{home}/.rustup" \
      " sh -c \"curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs" \
      ' | sh -s -- -y --default-toolchain stable --profile minimal"'
    user deployer
    not_if "test -x #{cargo_home}/bin/rustc"
  end
else
  exit
end

# Ruby ビルド。YJIT がビルドに含まれていなければ --force で作り直す。
# RubyVM::YJIT.enabled? は「ランタイムで有効か」で既定 false のため、
# --yjit で起動して「ビルドに含まれるか」を判定する（含まれれば冪等に skip）。
# あわせて、過去に OpenSSL を同梱ビルドした Ruby も作り直す（上の env のコメント参照）。
guard = "#{env}RBENV_VERSION=#{version} #{rbenv} exec ruby --yjit -e 'exit RubyVM::YJIT.enabled?'"
guard += " && #{build_opts_check}" if build_opts_check

execute "rbenv install #{version} for #{deployer}" do
  command "#{env}#{rbenv} install --force #{version}"
  user deployer
  not_if guard
end

# ビルド結果を検証する。YJIT は Rust が無いと configure 時に黙って外れ、
# エラーを出さないまま YJIT 抜きの Ruby が完成して本番に載りうる（実測で
# バイトコード実行が 24-25% 遅くなる / pooza/chubo2#69）。上の not_if は
# 「YJIT が無ければ作り直す」だけで、作り直した結果は誰も見ていないため、
# ここで落として気づけるようにする。冪等性より検知を優先し毎回実行する。
# ⚠ user を省くと root で走る。Ubuntu は env に RBENV_ROOT を持つので通るが、
# FreeBSD は env が空なので root の ~/.rbenv を見て「未導入」で落ちる（pooza/chubo2#259）。
execute "verify YJIT is built into ruby #{version}" do
  command "#{env}RBENV_VERSION=#{version} #{rbenv} exec ruby --yjit -e 'exit RubyVM::YJIT.enabled?'"
  user deployer
end

execute "rbenv global #{global} for #{deployer}" do
  command "#{env}#{rbenv} global #{global}"
  user deployer
  not_if "#{env}#{rbenv} global | grep -qx #{global}"
end

# ログインシェルで rbenv を有効化する。これが無いと login shell（rc.d の
# `bash -lc` 経由起動を含む）で shims が PATH に載らず OS 同梱 ruby に
# フォールバックし、意図した版で起動しない。本番と同じ 2 行を冪等に追記する。
execute "rbenv init for #{deployer} login shell" do
  command %(printf '%s\\n' 'export PATH="$HOME/.rbenv/bin:$PATH"' 'eval "$(rbenv init - bash)"' >> #{home}/.bash_profile)
  user deployer
  not_if "grep -q 'rbenv init' #{home}/.bash_profile 2>/dev/null"
end
