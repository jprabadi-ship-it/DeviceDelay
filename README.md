# DeviceDelay

Mac の音を、**複数の出力機器から同時に**鳴らし、**機器ごとに遅れと音量**を変えられる macOS のメニューバー常駐アプリです。HDMI のテレビだけ音が遅れる、といったずれを、早いほうの機器を遅らせて合わせます。

- 製品ページ: https://devicedelay.gigowat.com/
- ダウンロード: [最新版](https://github.com/jprabadi-ship-it/DeviceDelay/releases/latest)（公証済みの dmg）

## できること

- つながっている出力機器を一覧にし、チェックした機器から同時に鳴らす
- 機器ごとの遅れ（0〜1000ms、1ms 刻み）と音量。スライダーはマウスのホイールでも動く
- システム音（通知音・警告音）だけを、選んだ1台から鳴らす
- 「ディレイを有効にする」を外せば、ふだんの鳴り方に戻る。「遅延をすべて 0 ms に戻す」もある
- ログイン時に起動

## 動作環境

- macOS 14.2 以降（Apple Silicon / Intel）。macOS 27.3 で動作確認
- 「プライバシーとセキュリティ」→「システムオーディオ録音」の許可が必要です（Mac の音を受け取るため。録音や送信はしません）

## ご注意

- すべての機器に、もとから 60ms の遅れが乗ります（音をためておく分）。機器どうしの差を合わせる道具です。
- **SoundSource を使っている場合**は、SoundSource の設定の「除外するアプリケーション」に DeviceDelay を入れてください。入れていないと、音が回り込むおそれがあるため始まりません。
- 受け取った音が異常に大きくなったら、その場で無音にして止めます（安全装置）。
- アプリが自分で鳴らす通知音（そのアプリのプロセスから出る音）は、システム音として分けられません。
- 通信するのは、起動時の新しい版の確認（https://gigowat.com/updates/devicedelay.json）だけです。メニューでオフにできます。
- 記録: `~/Library/Logs/DeviceDelay.log`

## ビルド

```sh
scripts/build-app.sh            # /tmp/devicedelay-stage/DeviceDelay.app
scripts/build-app.sh install    # /Applications に入れて起動
scripts/release.sh              # 署名・公証済みの dmg（build/）
scripts/make-icon.sh            # アイコン（Resources/AppIcon.icns）
```

## ライセンス

MIT License（[LICENSE](LICENSE)）
