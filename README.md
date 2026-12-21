# AI Quota HUD

Windows 向けの超コンパクトな AI クォータ常駐ミニ HUD です。  
**Claude**・**ChatGPT (Codex)**・**Gemini (Antigravity)** の **5時間枠（上弧）** と **週枠（下弧）** を、T3 Code などの本体を一切改造せずにデスクトップ上に常時表示します。

## 特徴

- **アップデート耐性ゼロ影響**: T3 Code 本体や各アプリには一切手を加えない独立オーバーレイ
- **Codex 式 上下スプリットリング × 3連**:
  - 上弧 = **5時間枠** の残量
  - 下弧 = **週枠** の残量
  - 残量 20% 以下で自動的に赤く警告表示
- **超省スペース & ネイティブ軽量**: Windows 標準 WPF 製（追加パッケージ不要、約 130×42px）
- **非同期ライブ自動ループ**: 各社の公式 CLI のみを経由して並列取得（APIキーや認証ファイルの直読みなし）
- **ドラッグ移動 & 自動復帰**: 好きな場所へ配置でき、タスクバー下に潜らないクランプ制御＋再ダブルクリックで右下へ呼び戻し

## 動作要件（Windows）

- Windows 10 / 11（PowerShell 5.1 / WPF 標準搭載）
- Python 3.10+（標準ライブラリのみ使用、`pip install` 不要）
- 監視したい各プロバイダの公式 CLI（ログイン済み）:
  - **Claude**: `claude`（Claude Code CLI）— `claude -p "/usage" --output-format json`
  - **ChatGPT**: `codex`（Codex CLI）— `codex app-server` JSON-RPC (`account/rateLimits/read`)
  - **Gemini**: `agy`（Antigravity CLI v1.5.22+）— `agy usage --json`

## 使い方

1. リポジトリをクローンします：
   ```powershell
   git clone https://github.com/sazza3104/Ai-Quota-hud.git
   cd Ai-Quota-hud
   ```
2. （任意）デスクトップに起動ショートカットを作成します：
   ```powershell
   powershell -ExecutionPolicy Bypass -File .\install-shortcut.ps1
   ```
3. デスクトップの **「T3 Quota HUD」** または `Launch-HUD.vbs` をダブルクリックすると、黒いコンソール画面なしで常駐起動します。

### 操作方法

- **左ドラッグ**: 好きな位置へ移動（自動保存）
- **ホバー**: 5時間枠・週枠の正確な `%` とリセット時刻を表示
- **右クリック**:
  - 今すぐ更新（3社ライブ取得）
  - 自動更新ループ間隔（`1分 / 2分 / 5分 / 手動のみ`）
  - サイズ（`極小 Mini / 標準 Compact / 数値付き Normal`）
  - 配色（`ブランド色 / 残量アラート色`）
  - 不透明度（`100% / 94% / 80% / 65%`）
  - デモ表示（3社サンプル確認）
  - 常に最前面（Topmost）
- **タスクトレイ**: ダブルクリックで表示／非表示、右クリックで「右下に呼び戻す」

## ファイル構成

- `T3QuotaHud.ps1` — WPF 製フローティング HUD 本体
- `fetch_quotas.py` — Claude / Codex / Antigravity の並列クォータ取得スクリプト
- `Launch-HUD.vbs` / `Launch-HUD.bat` — コンソール非表示ランチャー
- `install-shortcut.ps1` — デスクトップショートカット作成スクリプト
- `claude_statusline_bridge.py` / `setup_claude_statusline.ps1` — Claude Code `statusLine` 連携用（フォールバック用・任意）

## License

MIT
