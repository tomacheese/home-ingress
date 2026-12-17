# AGENTS.md

## Language

- PR・Issue・コミットの説明、コードコメント、README は日本語で書く。
- エラーメッセージは英語で書く。

## Verification Environment

- ローカル Docker のみを使う。ダミー DNS（dnsmasq）、ダミー API、ダミー cloudflared で検証する。
- 実機でしか確認できない項目は、PR 本文に `Verification: pending` と書き、draft の PR にする。
- 本番マシンへの配置は検証に含めない。
