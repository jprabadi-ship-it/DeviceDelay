#!/bin/zsh
# 手元用の入口。中身は scripts/build-app.sh（./build.sh install で /Applications に上書きして起動）
exec "${0:A:h}/scripts/build-app.sh" "$@"
